defmodule KilnCMSWeb.Router do
  use KilnCMSWeb, :router

  # Also imports `AshAuthentication.Phoenix.Plug`, which provides `set_actor/2`
  # (since ash_authentication_phoenix 3.0 it delegates to
  # `AshAuthentication.Plug.Helpers`, so importing that too is ambiguous).
  use AshAuthentication.Phoenix.Router

  # Content-Security-Policy. Directives shared by every browser response; the
  # `script-src` directive is finalized per-pipeline (see `put_*_browser_csp`).
  # `style-src` keeps 'unsafe-inline' because inline `style=` attributes can't
  # carry a nonce, and templates and blocks use them (focal points, column
  # widths, chart bars); the brand tokens and a site's custom CSS are `<style>`
  # elements too. Reviewed for 1.0 (#1615): without script, injected CSS can
  # restyle a page, but the only requests it can make go to origins `img-src`
  # and `font-src` already trust. Everything else is locked to same-origin.
  @img_src_base "img-src 'self' data: blob:"

  # `<video>`/`<audio>`/`<track>` sources (#494). Without an explicit
  # `media-src` these fall back to `default-src 'self'`, which is correct for
  # the app-served `/media/:id/stream` route but blocks a public item served
  # from a CDN — so this carries the same operator-configured external hosts
  # `img-src` does (see `base_csp/0`), because it is the same CDN.
  @media_src_base "media-src 'self' blob:"

  # `connect-src` is `'self'` alone (#1615; threat-model residual 12). Every
  # socket Kiln's own pages open is same-origin — `/live`, `/ws/collab`, the
  # longpoll fallback, passkey `fetch`es — and CSP3 matches `'self'` against
  # `ws:`/`wss:` on the page's own host and port, so the `ws: wss:` this used to
  # carry only ever admitted websockets to OTHER hosts: an exfiltration channel
  # for any script that got past `script-src`. A site's code injection adds its
  # vendors' origins (`wss://` included) per site; see `Plugs.CodeInjection`.
  @connect_src "connect-src 'self'"

  @base_csp "default-src 'self'; " <>
              "style-src 'self' 'unsafe-inline'; " <>
              "#{@img_src_base}; " <>
              "#{@media_src_base}; " <>
              "font-src 'self' data:; " <>
              "#{@connect_src}; " <>
              "frame-src 'self' https://www.youtube.com https://player.vimeo.com; " <>
              "object-src 'none'; base-uri 'self'; " <>
              "frame-ancestors 'self'; form-action 'self'"

  # Static CSP placeholders for Sobelow / `put_secure_browser_headers`; the
  # `put_*_browser_csp` plugs immediately replace these with per-request nonces.
  @browser_csp_headers %{
    "content-security-policy" => "script-src 'self'; #{@base_csp}"
  }

  @dev_browser_csp_headers %{
    "content-security-policy" => "script-src 'self' 'unsafe-inline' 'unsafe-eval'; #{@base_csp}"
  }

  # CSP for the Swagger UI explorer (issue #37; gated by `:api_docs` since
  # #567 — this policy is one reason not to ship it to production). Swagger UI
  # loads its bundle/CSS from cdnjs and runs one inline boot script, which gets a
  # per-request nonce (see `put_swagger_csp`). `style-src` keeps 'unsafe-inline'
  # because swagger-ui injects un-nonced inline styles.
  @swagger_csp "default-src 'self'; " <>
                 "style-src 'self' 'unsafe-inline' https://cdnjs.cloudflare.com; " <>
                 "img-src 'self' data: blob: https://cdnjs.cloudflare.com; " <>
                 "font-src 'self' data: https://cdnjs.cloudflare.com; " <>
                 "connect-src 'self'; object-src 'none'; base-uri 'self'; " <>
                 "frame-ancestors 'self'; form-action 'self'"

  @swagger_csp_headers %{
    "content-security-policy" => "script-src 'self' https://cdnjs.cloudflare.com; #{@swagger_csp}"
  }

  pipeline :graphql do
    plug KilnCMSWeb.Plugs.RateLimit, :gql
    # Anonymous GET queries become CDN-cacheable with an ETag; anything carrying
    # a credential is `private, no-store`. Mutations are never cached: Absinthe
    # refuses them over GET, and only a 200 without `errors` qualifies.
    # First in the pipeline so its `before_send` is registered even for a
    # request a later plug refuses — a batch rejected below still leaves with
    # an explicit `private, no-store` rather than no directive for a CDN to
    # interpret.
    plug KilnCMSWeb.Plugs.PublicCache, graphql: true
    # A batched body (a JSON array of operations) is refused past a size, and
    # every operation in it after the first is charged to `:gql` as well.
    # Introspection is refused by the document pipeline (`KilnCMSWeb.GraphqlLimits`),
    # which replaced the `DisableGraphqlIntrospection` plug that stood here.
    plug KilnCMSWeb.Plugs.GraphqlBatchLimit, :gql
    plug KilnCMSWeb.Plugs.LoadFromBearer
    plug :set_actor, :user
    # API keys (`Authorization: Bearer kiln_…`) as an alternative to a JWT.
    plug KilnCMSWeb.Plugs.ApiKeyAuth, loads_bearer: true
    # A JWT whose account its site holds for a second factor is refused on
    # every request (#2247). API keys are exempt.
    plug KilnCMSWeb.Plugs.SecondFactorBearer
    # A mutation is a `POST` like any other — see the JSON:API pipeline.
    plug KilnCMSWeb.Plugs.Idempotency
    # `X-Kiln-On-Behalf-Of` on a mutation: provenance for a draft-write key (#2273).
    plug KilnCMSWeb.Plugs.OnBehalfOf
    plug AshGraphql.Plug
  end

  # The CSP map below is a static policy that sobelow cannot evaluate (it interpolates
  # @base_csp); the put_*_csp plug after it sets the final header on every response.
  # sobelow_skip ["Config.CSP"]
  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    # `/es/editor` → session locale + `/editor`: a LiveView cannot join under
    # a locale prefix (#1699).
    plug KilnCMSWeb.Plugs.LiveLocalePrefix
    plug :put_root_layout, html: {KilnCMSWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers, @browser_csp_headers
    plug :put_browser_csp
    # A site's own object storage (#1559): its bucket's origin in img-src and
    # media-src, for this site's pages only. After `put_browser_csp`, whose
    # header it widens.
    plug KilnCMSWeb.Plugs.SiteStorageCsp
    plug :load_from_session
    # The site's idle timeout and "sign out everyone" (#2246): a session that
    # is no longer good is served signed out. After `load_from_session`, whose
    # user it judges, and writing no session or cookie — this pipeline serves
    # public pages a shared cache may store (#699).
    plug KilnCMSWeb.Plugs.IdleTimeout, :session
    # A signed-in account its site holds for a second factor it has not set
    # up goes to `/account/two-factor` before anything else (#2247). After the
    # idle timeout, so a session that is no longer good goes to sign-in
    # instead; writes no session either, and its redirect is not cacheable.
    plug KilnCMSWeb.Plugs.SecondFactorGate, :redirect
  end

  # Dev-only browser tooling (AshAdmin, LiveDashboard, API explorers) ships its
  # own inline scripts/styles, so it gets a relaxed `script-src`. These routes
  # only exist when `dev_routes` is enabled, never in production.
  # The CSP map below is a static policy that sobelow cannot evaluate (it interpolates
  # @base_csp); the put_*_csp plug after it sets the final header on every response.
  # sobelow_skip ["Config.CSP"]
  pipeline :browser_dev_tools do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {KilnCMSWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers, @dev_browser_csp_headers
    plug :put_dev_browser_csp
    plug :load_from_session
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug KilnCMSWeb.Plugs.RateLimit, :api
    plug KilnCMSWeb.Plugs.LoadFromBearer
    plug :set_actor, :user
    # API keys (`Authorization: Bearer kiln_…`) as an alternative to a JWT.
    plug KilnCMSWeb.Plugs.ApiKeyAuth, loads_bearer: true
    # A JWT whose account its site holds for a second factor is refused on
    # every request (#2247). API keys are exempt.
    plug KilnCMSWeb.Plugs.SecondFactorBearer
    # The OpenAPI document is served from inside the `KilnCMSWeb.AshJsonApiRouter`
    # forward below, so there is no route here to gate. This plug knows the two
    # documentation paths and passes every other `/api` request through (#567).
    plug KilnCMSWeb.Plugs.ApiDocs
  end

  # `GET /api/feed` (#2275): `:api` without `accepts ["json"]`, which would
  # answer an `EventSource`'s `Accept: text/event-stream` with a 406. The
  # connect budget is charged first, ahead of `:api` and the credential
  # plugs, like the `/ws/*` joins (`KilnCMSWeb.SocketJoinBudget`), and is
  # refused with the stream's own `200` + `event: busy` rather than a 429,
  # which a native `EventSource` would never retry. A bad bearer or key is
  # the same 401 as on every other `/api` route.
  pipeline :feed do
    plug KilnCMSWeb.FeedStream.JoinBudget
    plug KilnCMSWeb.Plugs.RateLimit, :api
    plug KilnCMSWeb.Plugs.LoadFromBearer
    plug :set_actor, :user
    plug KilnCMSWeb.Plugs.ApiKeyAuth, loads_bearer: true
    plug KilnCMSWeb.Plugs.SecondFactorBearer
  end

  # `:api` plus a guard against the specific query-param shapes `ash_json_api`
  # 1.6.6 has no parser clause for (#763) — a separate pipeline because the
  # guard is meaningless for our own hand-written `/api` handlers, which
  # already go through `KilnCMSWeb.Params` (#751).
  pipeline :ash_json_api do
    plug KilnCMSWeb.Plugs.AshJsonApiParams
    # `filter[...]` and `custom_filter[_native]` are priced as GraphQL prices
    # them, and refused over the same cap.
    plug KilnCMSWeb.Plugs.JsonApiFilterLimit
    # Headless draft mode (#1887): a preview token becomes a read grant for the
    # one record it names. After the auth plugs, so it adds to the actor.
    plug KilnCMSWeb.Plugs.PreviewGrant
    # Which API this is, for the answer to a write that lost a race (409).
    plug KilnCMSWeb.Plugs.JsonApiSurface
    # `If-Match` on a single-record write → the action's version check (412).
    plug KilnCMSWeb.Plugs.IfMatch
    # `X-Kiln-On-Behalf-Of` on a create: provenance for a draft-write key (#2273).
    plug KilnCMSWeb.Plugs.OnBehalfOf
    # `Idempotency-Key` on a write: claim it, or replay what the first attempt
    # answered. Runs after the auth plugs above — the key is scoped to the actor.
    plug KilnCMSWeb.Plugs.Idempotency
  end

  # The media upload API's own, much tighter, per-address budget — on top of
  # `:api`'s (see the `/api/media` scope below).
  pipeline :media_upload do
    plug KilnCMSWeb.Plugs.RateLimit, :media_upload
  end

  # Shared-cache headers for anonymous reads of a headless read surface —
  # `public` + a body ETag + 304s for a request with no credential, `private,
  # no-store` for one with. See `KilnCMSWeb.Plugs.PublicCache` for exactly what
  # counts as anonymous and why a surface must be audited before joining.
  pipeline :public_cache do
    plug KilnCMSWeb.Plugs.PublicCache
  end

  # Headless sign-in — exchanges credentials for a bearer token (issue #37).
  # Tight per-IP `:auth` limit to slow credential stuffing; no bearer/actor
  # plugs (this is the endpoint that *issues* the token).
  pipeline :api_auth do
    plug :accepts, ["json"]
    plug KilnCMSWeb.Plugs.RateLimit, :auth
  end

  # The updater's own routes (ADR 0121), and nothing else's: the program
  # outside the app that swaps the image presents a credential of its own
  # (`Bearer kilnup_…`, `KilnCMS.Security.UpdaterCredential`). Never `:api`:
  # `ApiKeyAuth` there answers 401 for a bearer it does not know. No session,
  # no JWT, no API key, so nothing but that credential is read. On the `:auth`
  # bucket, like the other routes that judge a credential themselves.
  pipeline :updater do
    plug :accepts, ["json"]
    plug KilnCMSWeb.Plugs.RateLimit, :auth
    plug KilnCMSWeb.Plugs.UpdaterAuth
  end

  # MCP (Model Context Protocol) — LLM authoring clients (docs/mcp.md).
  # API-key-only, `required?: true`: unlike `:api` there is no anonymous or JWT
  # access here, a missing/invalid `Bearer kiln_…` key is a 401. What a key may
  # do is enforced by the resource policies (its `access` scope + the owning
  # user's role), not by the transport.
  pipeline :mcp do
    plug :accepts, ["json"]
    plug KilnCMSWeb.Plugs.RateLimit, :api
    # A batched body (a JSON array of messages) is refused past a size, and
    # every message in it after the first is charged to `:api` as well.
    plug KilnCMSWeb.Plugs.McpBatchLimit, :api

    plug KilnCMSWeb.Plugs.RequireApiKey

    # The key that plug verified, remembered on this node so a later `:api`
    # refusal of it can alert (`KilnCMS.Security.ApiKeyTrip`).
    plug KilnCMSWeb.Plugs.RememberApiKey

    # Tells an action this is a tool call: `update_*` refuses a live or
    # scheduled record, and no tool sets a publish date, here and nowhere
    # else (`KilnCMS.CMS.Validations.McpDraftOnly`); the tools that change
    # the public site at once take a key with the live-writes capability
    # (`KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites`).
    plug KilnCMSWeb.Plugs.McpSurface

    # Which tools the key's owner may use can't be told while their membership
    # of the site can't be read.
    plug KilnCMSWeb.Plugs.McpMembershipCheck
  end

  # Swagger UI explorer — serves the published OpenAPI spec interactively in all
  # environments (issue #37). Relaxed, swagger-specific CSP (`@swagger_csp`) plus
  # a per-request nonce for swagger-ui's inline boot script.
  # The CSP map below is a static policy that sobelow cannot evaluate (it interpolates
  # @base_csp); the put_*_csp plug after it sets the final header on every response.
  # sobelow_skip ["Config.CSP"]
  pipeline :swagger_ui do
    plug :accepts, ["html"]
    # Bound unauthenticated browsing of the docs explorer (#225). The `docs`
    # bucket is generous enough for interactive use but caps sustained crawler
    # traffic against the UI + forwarded spec.
    #
    # Before the `:api_docs` gate, deliberately: a refusal is still a request,
    # and an unmetered 404 is an unauthenticated endpoint someone can hammer
    # for free.
    plug KilnCMSWeb.Plugs.RateLimit, :docs
    # Off in production by default (#567) — see `KilnCMSWeb.Plugs.ApiDocs`.
    plug KilnCMSWeb.Plugs.ApiDocs
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers, @swagger_csp_headers
    plug :put_swagger_csp
  end

  # The GraphQL schema as SDL (`KilnCMSWeb.ApiSpecController`). Not `:api`:
  # that pipeline's `accepts ["json"]` would answer a codegen tool asking for
  # `application/graphql` with a 406. Metered on the `:docs` bucket, as the
  # OpenAPI explorer is, and an API key is the only credential it reads.
  pipeline :api_spec do
    plug KilnCMSWeb.Plugs.RateLimit, :docs
    plug KilnCMSWeb.Plugs.ApiKeyAuth
  end

  # Auth pages get a tighter per-IP limit to slow credential stuffing.
  # The CSP map below is a static policy that sobelow cannot evaluate (it interpolates
  # @base_csp); the put_*_csp plug after it sets the final header on every response.
  # sobelow_skip ["Config.CSP"]
  pipeline :browser_auth do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    # `/es/sign-in` → session locale + `/sign-in` (#1699), as on `:browser`.
    plug KilnCMSWeb.Plugs.LiveLocalePrefix
    plug :put_root_layout, html: {KilnCMSWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers, @browser_csp_headers
    plug :put_browser_csp
    # The human-verification widget's origin (#2249), only while a challenge
    # can be shown; the header is untouched otherwise.
    plug KilnCMSWeb.Plugs.ChallengeCsp
    # `:auth`, except on the registration POST, which gets its own tighter
    # bucket so the two registration doors agree (#724) — see
    # `KilnCMSWeb.Plugs.AuthRateLimit`.
    plug KilnCMSWeb.Plugs.AuthRateLimit
    # The client and org the sign-in actions' audit hooks record (#2241).
    plug KilnCMSWeb.Plugs.SecurityContext
    # Remember-me is read *only* here, not on `:browser` (#699), and the reason
    # is the public delivery surface. `sign_in_with_remember_me` signs the
    # visitor in by writing the session, so `Plug.Session` emits `Set-Cookie` —
    # and `ContentController` marks ungated pages `public, max-age=60`. A shared
    # cache is then free to store one remembered editor's session cookie against
    # a public URL and hand it to every anonymous visitor for the next minute.
    # It also does a JWT verify plus two DB reads, which on `:browser` would run
    # ahead of the `:delivery` bucket that is supposed to bound exactly that.
    #
    # Nothing is lost: a remembered visitor who opens an authoring URL is
    # redirected here by `:live_user_required`, is signed in by this plug, and
    # `Plugs.ReturnTo` below sends them straight back. Two extra redirects, and
    # the credential is only read on the surface that exists to establish
    # sessions.
    #
    # Ahead of `load_from_session` so the sign-in is resolved within the same
    # request. Safe there because the plug is a no-op when the session already
    # names a user, so it cannot swap a live session for a stale cookie.
    #
    # The idle timeout (#2246) is judged first: an idle remember-me cookie, or
    # one older than the site's last "sign out everyone", does not sign in.
    plug KilnCMSWeb.Plugs.IdleTimeout, :remember_me
    # `sign_in_with_remember_me`, which also marks the session it restores as
    # a remember-me sign-in (#2247, `KilnCMSWeb.SignInMarker`).
    plug KilnCMSWeb.Plugs.RememberMeSignIn
    # Says why, when the session names a token revoked for inactivity or by
    # "sign out everyone" — read before `load_from_session` drops it (#2246).
    plug KilnCMSWeb.Plugs.IdleTimeout, :notice
    plug :load_from_session
    # As on `:browser`, and this pipeline may write: the token leaves the
    # session and the remember-me cookie is deleted (#2246).
    plug KilnCMSWeb.Plugs.IdleTimeout, {:session, writes_session?: true}
    # A passkey-only account past its site's deadline whose session never
    # passed the passkey (a password session from before the deadline, or one
    # the remember-me cookie restored above) goes through the passkey step-up
    # rather than keeping password-only access (#2247).
    plug KilnCMSWeb.Plugs.PasskeyStepUp
    # After the two above, because it needs whichever of them resolved the user
    # — and it covers the remember-me path, which never reaches
    # `AuthController.complete_sign_in/3` (#675).
    plug KilnCMSWeb.Plugs.LiveSocketId
    # Notes which browser a new session signed in from, and its remember-me
    # cookie, on the response that establishes it (#1823) — for the session
    # list in settings, and so signing that session out retires the cookie too.
    plug KilnCMSWeb.Plugs.SessionTracking
    # A visitor the remember-me cookie just signed in goes on to the console
    # page that sent them here. Last, so the session is judged and marked first.
    plug KilnCMSWeb.Plugs.ReturnTo, :resume
  end

  # The console page a signed-out visitor asked for, kept so that signing in
  # goes back to it. Its own pipeline, for the console's scope only: it writes
  # the session, which `:browser` must not (#699, public pages are cacheable).
  pipeline :console_return_to do
    plug KilnCMSWeb.Plugs.ReturnTo, :remember
  end

  # Preview endpoint — authorized by a signed token, not a session/bearer.
  # Tightly rate-limited per IP so a leaked/guessable token can't be used to
  # enumerate or scrape draft content. Accepts html so a browser opening the
  # link is redirected to the shared human view (#379); JSON is the default.
  # The CSP map below is a static policy that sobelow cannot evaluate (it interpolates
  # @base_csp); the put_*_csp plug after it sets the final header on every response.
  # sobelow_skip ["Config.CSP"]
  pipeline :preview do
    plug :accepts, ["json", "html"]
    # The html branch only ever redirects to the live view, but set the secure
    # browser headers + CSP regardless (harmless on the JSON responses). The
    # nonce policy, not a nonce-less one (#3267): a raise in the action reaches
    # the error renderer with the conn this pipeline built, and its page renders
    # the root layout, whose inline theme script runs only under its nonce.
    plug :put_secure_browser_headers, @browser_csp_headers
    plug :put_browser_csp
    plug KilnCMSWeb.Plugs.RateLimit, :preview
  end

  # The human token-preview page (#379): browser pipeline for the LiveView,
  # fronted by the same tight :preview rate limit.
  pipeline :preview_page do
    plug KilnCMSWeb.Plugs.RateLimit, :preview
  end

  # Light per-IP ceiling for public HTML delivery (especially cache-miss paths).
  # Headless draft mode on the fired-artifact and visual-editing reads (#1887);
  # `/api/json` takes the same plug in `:ash_json_api`.
  pipeline :preview_grant do
    plug KilnCMSWeb.Plugs.PreviewGrant
  end

  # `/media/:id/t/:ops` — see the scope that uses it.
  pipeline :media_transform do
    plug KilnCMSWeb.Plugs.RateLimit, :media_transform
    plug :fetch_session
    # A GET-only image route has no state to forge, but every pipeline that
    # reads the session carries the check (sobelow Config.CSRF). On a GET it
    # verifies nothing and, since nothing here asks for a token, writes no
    # cookie — which matters: a Set-Cookie would make the image uncacheable.
    plug :protect_from_forgery
    plug :load_from_session
    plug :read_only_session
    # A session no longer good under the site's idle timeout or "sign out
    # everyone" (#2246) is served as anonymous. Reads only.
    plug KilnCMSWeb.Plugs.IdleTimeout, :read_only
    # An image cannot follow a redirect: an account held for a second factor
    # (#2247) is served as anonymous here instead.
    plug KilnCMSWeb.Plugs.SecondFactorGate, :read_only
  end

  pipeline :delivery do
    plug KilnCMSWeb.Plugs.RateLimit, :delivery
    # Per-site code injection (#490). ONLY here — the root layout is shared with
    # the editor console, so "delivery only" is enforced by which pipeline the
    # plug lives in rather than by a conditional in the template. Runs after
    # `:browser`'s `put_browser_csp`, because it rewrites the header that plug
    # set.
    plug KilnCMSWeb.Plugs.CodeInjection
  end

  # Passphrase submissions against locked content (#496). CSRF applies (the form
  # is server-rendered into the visitor's own session by the lock page), and the
  # tight `:unlock` bucket is what bounds guessing at a shared secret.
  pipeline :content_unlock do
    plug KilnCMSWeb.Plugs.RateLimit, :unlock
  end

  # Public form submissions (admin-defined forms). No CSRF — the endpoints
  # are anonymous and fired artifacts couldn't carry a token; abuse is
  # bounded by the honeypot + the tight :form rate bucket.
  # The CSP map below is a static policy that sobelow cannot evaluate (it interpolates
  # @base_csp); the put_*_csp plug after it sets the final header on every response.
  # sobelow_skip ["Config.CSP"]
  pipeline :public_form do
    plug :accepts, ["html", "json"]
    # The on-site answers (thank-you, not-found, the 422 re-render) and the
    # newsletter pages render the site's public layout (#2338), so they get the
    # per-request nonce policy like `:browser` (#2715): without the nonce the
    # root layout's inline theme script never runs, and every one of these
    # pages rendered light whatever the visitor's system or chosen theme. None
    # of them is shared-cacheable, so a nonce in the body is never replayed.
    # (An *embedded* submission swaps in the embed CSP; a form that draws a
    # challenge widget widens `script-src` on the re-render, nonce kept; see
    # FormController.submit/2.)
    plug :put_secure_browser_headers, @browser_csp_headers
    plug :put_browser_csp
    # The same pages draw the site's logo and brand images, which a site with
    # its own object storage (#1559) serves from its bucket's origin: widen
    # `img-src`/`media-src` as `:browser` does (#3266). After `put_browser_csp`,
    # whose header it widens; an embedded submission's swap to the embed CSP
    # replaces it, which is right, since that page draws no site chrome.
    plug KilnCMSWeb.Plugs.SiteStorageCsp
    plug KilnCMSWeb.Plugs.RateLimit, :form
  end

  # The newsletter confirmation page (#1664) rides `:browser` for its session,
  # CSRF and root layout; this adds the `:form` bucket every other public
  # newsletter endpoint carries.
  pipeline :newsletter_confirm do
    plug KilnCMSWeb.Plugs.RateLimit, :form
  end

  # Inbound payment-provider webhooks (#337 Phase 2). No CSRF and no session — the
  # caller is the payment provider, not a browser; authorization is the
  # `Stripe-Signature` HMAC over the raw body (preserved by
  # `KilnCMSWeb.Plugs.RawBodyReader`). Its own rate bucket, because the provider
  # bursts from a small egress IP set and a dropped entitlement event locks a
  # paying member out. No secure-browser-headers: the response is an empty JSON
  # ack, never rendered.
  pipeline :provider_webhook do
    plug :accepts, ["json"]
    plug KilnCMSWeb.Plugs.RateLimit, :billing_webhook
  end

  # Plugin endpoints (#2272, `Kiln.Plugin.plug_routes/0`): a webhook receiver, a
  # JSON endpoint, a feed variant. Same posture as `:provider_webhook` and for
  # the same reason: the caller is a machine, so there is no CSRF check and no
  # session read (`conn.assigns.current_user` is never set; the plugin
  # authenticates its own caller). Deliberately no `:accepts`, so a plugin can
  # answer any content type, and no browser headers: the response is the
  # plugin's to shape. The tenant is already on `conn.assigns.current_org` from
  # the endpoint's `SetTenant`. Its own bucket, so a plugin's traffic cannot
  # spend the budget of the core APIs.
  pipeline :plugin_endpoint do
    plug KilnCMSWeb.Plugs.RateLimit, :plugin_endpoint
  end

  # The ActivityPub inbox (#491). Same situation as a payment webhook and the
  # same shape: no CSRF, no session, the caller is a remote server, and
  # authorization is an HTTP Signature over the raw body (preserved by
  # `KilnCMSWeb.Plugs.RawBodyReader`). No `:accepts` — a fediverse server sends
  # `application/activity+json`, which Phoenix does not negotiate.
  pipeline :activitypub_inbox do
    plug KilnCMSWeb.Plugs.RateLimit, :api
  end

  # The iframe page for an embeddable form. A page load, not a submission, so it
  # gets the generous `:delivery` ceiling rather than the tight `:form` bucket.
  # The controller replaces the CSP with `KilnCMSWeb.Embed.content_security_policy/1`,
  # whose `frame-ancestors` permits the parents that form allows (#648).
  #
  # The pipeline's own policy carries a per-request nonce (#3267). The action
  # replaces it with the embed policy, which has none, on every page it sends,
  # so the shared-cacheable form page never carries a nonce. What does carry
  # this one is an error page: a raise in the action reaches the error renderer
  # with the conn as this pipeline left it (`Phoenix.Controller.Pipeline`
  # reraises with the conn from before the action), and that page renders the
  # root layout, whose inline theme script runs only under its nonce. It is
  # never shared-cacheable: `put_public` only runs inside the action.
  # The CSP map below is a static policy that sobelow cannot evaluate (it interpolates
  # @base_csp); the put_*_csp plug after it sets the final header on every response.
  # sobelow_skip ["Config.CSP"]
  pipeline :form_embed do
    plug :accepts, ["html"]
    plug :put_secure_browser_headers, @browser_csp_headers
    plug :put_browser_csp
    plug KilnCMSWeb.Plugs.RateLimit, :delivery
  end

  # The site's admin allowlist (#2248): the console and `/setup` are refused
  # outside the networks a site admin listed. FIRST in each gated
  # `pipe_through`, ahead of `fetch_session`, so a refused request reads no
  # session and is never signed in by a remember-me cookie. Which routes carry
  # which gate is pinned by `admin_allowlist_routes_test.exs`.
  pipeline :admin_allowlist do
    plug KilnCMSWeb.Plugs.AdminAllowlist, :html
  end

  # The same gate on the monitoring endpoints under `/api/security` (posture
  # and plugin health), answering in JSON.
  pipeline :admin_allowlist_api do
    plug KilnCMSWeb.Plugs.AdminAllowlist, :json
  end

  # The same list on every sign-in route, unless the site turned "Also
  # restrict sign-in" off (#2493): then members sign in from anywhere, and the
  # console behind `:admin_allowlist` still refuses them off the list.
  pipeline :sign_in_allowlist do
    plug KilnCMSWeb.Plugs.AdminAllowlist, {:html, :sign_in}
  end

  # The headless password sign-in follows the same setting, answering in JSON.
  pipeline :sign_in_allowlist_api do
    plug KilnCMSWeb.Plugs.AdminAllowlist, {:json, :sign_in}
  end

  # Every answer of an admin JSON surface is per-caller, refusals from later
  # plugs (ApiKeyAuth's 401, RateLimit's 429) included: `private, no-store`,
  # set just before the response is sent, whatever the handler chose.
  pipeline :no_store do
    plug :put_no_store
  end

  # Per-IP ceiling for unauthenticated infra/SEO endpoints (`/up` runs a DB
  # query; sitemap cache-misses do a table scan). Generous enough never to
  # throttle real probes/crawlers — see the `:probe` bucket.
  pipeline :probe do
    plug KilnCMSWeb.Plugs.RateLimit, :probe
  end

  # The console and `/setup`, behind the admin allowlist (#2248). The scope
  # below this one holds the signed-in routes that are not the console
  # (`/account`, the billing handoffs), which the allowlist leaves alone.
  scope "/", KilnCMSWeb do
    pipe_through [:admin_allowlist, :browser, :console_return_to]

    # First-run setup wizard (#1317). Anonymous by necessity — it exists to
    # create the account everything else authenticates as. The route-level gate
    # is UX only (SetupLive redirects home once an admin exists); the real gate
    # is the `:bootstrap_admin` policy + advisory lock in
    # `KilnCMS.Accounts.Bootstrap`, which hold for url-less joins and every
    # other path the router never sees.
    #
    # `session:` carries the address the allowlist admitted into the page's
    # signed LiveView session (#2248), as `ash_authentication_live_session`'s
    # own `"context"` does for the sessions below.
    live_session :first_run,
      session: {KilnCMSWeb.AdminAllowlist, :live_session, []},
      on_mount: [
        {KilnCMSWeb.AdminAllowlist, :gated},
        {KilnCMSWeb.LiveUserAuth, :assign_current_org}
      ] do
      live "/setup", SetupLive, :index
    end

    # The pre-generic editor URLs, removed at 1.0 (#1543): a 301 to
    # `/editor/content/page|post/:id` for bookmarks and mail sent by older
    # releases. Plain routes, outside the editor session: the target does the
    # sign-in and the gate. Declared before the delivery catch-alls far below.
    get "/editor/pages/:id", EditorAliasController, :page
    get "/editor/posts/:id", EditorAliasController, :post

    # Authoring UIs — editors and admins only.
    ash_authentication_live_session :editor_routes,
      on_mount: [
        # The admin allowlist (#2248), for a plugin view with no module hook.
        {KilnCMSWeb.AdminAllowlist, :gated},
        {KilnCMSWeb.LiveUserAuth, :current_user},
        {KilnCMSWeb.LiveUserAuth, :assign_current_org},
        {KilnCMSWeb.LiveUserAuth, :live_editor_required},
        {KilnCMSWeb.LiveUserAuth, :restore_locale},
        # In-app notifications (#1320). Last, because it needs the
        # `current_user` the first hook assigns — it subscribes that user's
        # notification topic so every console page's notification surface
        # updates live, instead of each of the 43 of them doing it itself.
        {KilnCMSWeb.LiveNotifications, :notifications}
      ] do
      live "/media", MediaLive, :index
      live "/editor", EditorLive, :index
      live "/editor/overview", OverviewLive, :index
      live "/editor/calendar", CalendarLive, :index
      live "/editor/tasks", TaskLive, :index
      # The notification inbox (#1320) — what the console has told this editor
      # about. Editor-gated like the rest; the rows themselves are self-only by
      # resource policy, so this page can only ever show the viewer's own.
      live "/editor/inbox", InboxLive, :index
      # Content releases (#500). Editor-gated like the rest; the actions that
      # actually ship content are admin-gated by the resource policy, not here.
      live "/editor/releases", ReleaseLive, :index
      live "/editor/releases/:id", ReleaseLive, :show
      live "/editor/translations", TranslationsLive, :index
      live "/editor/search", SearchPaletteLive, :index
      live "/editor/taxonomy", TaxonomyLive, :index
      # Editor-managed navigation menus (#466). Editorial, like taxonomy — the
      # menu list, and one menu's item tree.
      live "/editor/menus", MenuLive, :index
      live "/editor/menus/:id", MenuLive, :show
      live "/editor/analytics", AnalyticsLive, :index
      # Search synonyms and aliases (A7) — applied by every search surface.
      live "/editor/search-synonyms", SearchSynonymLive, :index
      # Site-wide broken outbound links (#474). Editorial, so it lives here
      # rather than under the admin session; the opt-in switch on the page is
      # admin-gated by the resource policy, not by the route.
      live "/editor/links", LinkReportLive, :index
      # SEO bulk editor (#2259): titles, descriptions, keyphrases and social
      # images across one type's documents, saved per row as the editor saves.
      live "/editor/seo", SeoBulkLive, :index
      live "/editor/settings", SettingsLive, :index
      # Generic editor route — works for any content type (incl. ones generated
      # by `mix kiln.gen.content`).
      # An unsaved new document: nothing is written until the writer's first
      # title or Save, then the same LiveView patches to the `:id` route. Must
      # precede it, or "new" would be read as an id.
      # The content tree for one type (#1597, D21). Per-type because a parent
      # is a record of the same type, so the tree cannot span types.
      live "/editor/structure/:type", StructureLive, :index
      # Derived organization (#1596): clusters, bulk tag review, the
      # under-organized queue, taxonomy health and gaps. Invisible (nav) and
      # empty when semantic search is off.
      live "/editor/organize", OrganizeLive, :index
      live "/editor/content/:type/new", ContentEditorLive, :new
      live "/editor/content/:type/:id", ContentEditorLive, :content
      live "/editor/preview/:kind/:id", PreviewLive, :show
      # In-context (front-end) editing on Kiln's own site (#354): renders the
      # page from the live draft with inline-editable text regions.
      live "/editor/site/:type/:slug", InContextEditLive, :edit
      # Presentation console (#355): iframe an EXTERNAL front end for side-by-side
      # editing, driven by bridge.js postMessage. Needs PRESENTATION_PREVIEW_URL.
      live "/editor/presentation/:type/:slug", PresentationLive, :show

      # Plugin editor panels (D18) — compiled in from each installed plugin's
      # `editor_routes/0`, editor-gated by this live_session like the rest.
      import KilnCMSWeb.PluginRouter
      plugin_editor_routes()
    end

    # Admin-only authoring UIs. Guarded at the router (live_session) level, not
    # just in each LiveView's mount/3, so non-admins can't mount the route.
    ash_authentication_live_session :admin_routes,
      on_mount: [
        {KilnCMSWeb.AdminAllowlist, :gated},
        {KilnCMSWeb.LiveUserAuth, :current_user},
        {KilnCMSWeb.LiveUserAuth, :assign_current_org},
        {KilnCMSWeb.LiveUserAuth, :live_admin_required},
        {KilnCMSWeb.LiveUserAuth, :restore_locale},
        # As in `:editor_routes` — these pages render the same console shell,
        # so the bell in their top bar has to be live too (#1320).
        {KilnCMSWeb.LiveNotifications, :notifications}
      ] do
      # The configuration hub (#1319) — a map of every settings screen, holding
      # no settings of its own. Admin-gated like the screens it points at.
      live "/editor/configure", ConfigureLive, :index
      live "/editor/trash", TrashLive, :index
      live "/editor/webhooks", WebhookLive, :index
      # Pathauto redirect management (#457) — list/prune automatic rows, add
      # manual redirects for legacy URLs.
      live "/editor/redirects", RedirectLive, :index
      # Bulk slug regeneration (#455) — dry-run preview + background apply.
      live "/editor/slugs", SlugRegenLive, :index
      # Team + granular-RBAC management (#332 slice 4).
      live "/editor/team", TeamLive, :index
      # The instance-wide account register: who has signed up, their platform
      # role, time-boxed elevations, reset links, and account removal. Separate
      # from `/editor/team`, which is about one site's memberships — see the
      # LiveView's moduledoc.
      live "/editor/accounts", AccountsLive, :index
      live "/editor/accounts/:id", AccountsLive, :show
      # Editorial automation (#342) — no-code "when X happens, do Y" rules.
      live "/editor/automation", AutomationLive, :index
      # Social accounts the `:social_post` automation reaction announces to
      # (#497). Admin-only: the stored credentials are the site's public voice.
      live "/editor/social", SocialLive, :index
      live "/editor/fields", FieldDefinitionLive, :index
      # Upload, preview and apply a field-definitions file (#2438).
      live "/editor/fields/sync", FieldSyncLive, :index
      live "/editor/types", TypeDefinitionLive, :index
      # Per-site syndication policy (#719) — which types appear in this site's
      # feeds and which carry their full body. Org-scoped for the same reason
      # branding is: full-text syndication is a disclosure decision, and it used
      # to live in a config file no tenant admin could reach.
      live "/editor/feeds", FeedSettingsLive, :index
      # Per-site safety fields — which fields of which types need a severity when
      # a published edit changes them. Org-scoped; writes are admin-only.
      live "/editor/safety-fields", SafetyFieldsLive, :index
      # Per-site locale fallback chains (`fr-CA → fr → en`) — what every
      # delivery surface serves when a translation is missing. Org-scoped: one
      # site's "never fall back" must not decide another's.
      live "/editor/locales", LocaleSettingsLive, :index
      # Per-site claim checking (#857) — whether the editor's Compliance panel
      # runs here, whether it gates publishing, and this site's own claims
      # vocabulary. Org-scoped for the reason feeds are: a hard publish refusal
      # used to live in a config file no tenant admin could reach.
      live "/editor/compliance", ComplianceLive, :index
      # White-label branding for the current site (#48) — name, logo, colour.
      # Org-scoped: you brand the site you're on (switch org by host).
      live "/editor/branding", BrandingLive, :index
      # The site's `/.well-known/security.txt` (RFC 9116, #1873). Org-scoped and
      # admin-only: a security contact is a statement on the whole site's behalf.
      live "/editor/security-txt", SecurityTxtLive, :index
      # IndexNow (#2257): whether publishing tells search engines which URLs
      # changed. Org-scoped and admin-only: it speaks for the whole site.
      live "/editor/indexnow", IndexNowLive, :index
      # The site's robots.txt rules and AI presets (#2469). Org-scoped and
      # admin-only: which crawlers may index the site speaks for all of it.
      live "/editor/robots-txt", RobotsTxtLive, :index
      # What happens when a new password is in a known breach (#2240). Org-scoped
      # and admin-only: it decides whether the site's administrators can be
      # refused a password.
      live "/editor/password-policy", PasswordPolicyLive, :index
      # The registration approval queue and its switch (#2251). Org-scoped and
      # admin-only by the tier gate AND the `OrgMembership` policies, which admit
      # an admin of the row's own org to list and decide registrations.
      live "/editor/registrations", RegistrationsLive, :index
      # The site's idle timeout and "sign out everyone" (#2246). Org-scoped and
      # admin-only by the tier gate AND the resource policy; enforcement is
      # `KilnCMSWeb.Plugs.IdleTimeout` and `KilnCMSWeb.IdleSession`.
      live "/editor/sessions", SessionPolicyLive, :index
      # The site's two-step sign-in requirement (#2247). Admin-only by the tier
      # gate AND the resource policy, and every save needs the admin's own fresh
      # second factor (`SaverVerifiedSecondFactor`). Not exempt from the
      # second-factor gate: a held admin enrolls before reaching it.
      live "/editor/two-factor", TwoFactorPolicyLive, :index
      # Per-site custom head/footer HTML for the DELIVERY site (#490). Admin-only
      # by the live session's tier gate AND the resource policy; the snippet is
      # rendered only by the `:delivery` pipeline, never here.
      live "/editor/code-injection", CodeInjectionLive, :index
      # The site's IP/CIDR block list (#2242). Admin-only by the tier gate AND the
      # resource policy; enforcement is `KilnCMSWeb.Plugs.IpBlock` and the sockets.
      live "/editor/ip-blocks", IpBlockLive, :index
      # The networks this site's console and sign-in may be reached from (#2248).
      # Admin-only by the tier gate AND the resource policy; enforcement is
      # `KilnCMSWeb.Plugs.AdminAllowlist` and `KilnCMSWeb.AdminAllowlist`.
      live "/editor/admin-allowlist", AdminAllowlistLive, :index
      # Per-class delivery ceilings by user agent (#2243). Admin-only by the tier
      # gate AND the resource policy; enforcement is `KilnCMSWeb.Plugs.RateLimit`
      # on the `:delivery` pipeline.
      live "/editor/bot-budgets", BotBudgetsLive, :index
      # The site's security audit log (#2241): sign-ins, lockouts, second factors,
      # roles, API keys. Admin-only by the tier gate AND the `Security.Event` policy;
      # the CSV download is the controller route below.
      live "/editor/security-log", SecurityLogLive, :index
      # The instance security log (#2541): events about the installation, not a
      # site (a canceled backup). Platform admins only: the page refuses anyone
      # else at mount, and `Security.InstanceEvent`'s policy decides every row.
      live "/editor/instance-security-log", InstanceSecurityLogLive, :index
      # The keys that sign published content, and rotating the ML-DSA-65 one
      # (#3829). Platform admins only: the page refuses anyone else at mount and
      # on each event, and `Provenance.SigningKey`'s policies decide the writes.
      live "/editor/content-signing", ContentSigningLive, :index
      # Which security events alert the site's admins, and how (#2245).
      # Admin-only by the tier gate AND the `CMS.SiteSecurityAlerts` policy.
      live "/editor/security-alerts", SecurityAlertsLive, :index
      # Which security settings are on, and what to fix first (#2252).
      # Admin-only by the tier gate AND the `Security.PostureReport` policy;
      # the deployment's checks are shown to platform admins only.
      live "/editor/security-posture", SecurityPostureLive, :index
      # In-app backups (#484) — status, "back up now", retention. Admin-only:
      # the artifact list names the database dump, and an editor has no action
      # to take on it. Restore stays a documented ops procedure.
      live "/editor/backups", BackupLive, :index
      # The in-app backup schedules (part of #2219): platform admins only,
      # checked in the LiveView as for `/editor/backups`.
      live "/editor/backups/schedules", BackupScheduleLive, :index
      # Where in-app backups are copied (#2220): platform admins only, checked
      # in the LiveView as for `/editor/backups`.
      live "/editor/backups/destinations", BackupDestinationsLive, :index
      # A backup run's log (part of #2230): platform admins only, checked in
      # the LiveView as for `/editor/backups`, and hidden while the console
      # shares an origin. The download is the controller route below.
      live "/editor/backups/log", BackupLogLive, :index
      # The backup settings, read-only (part of #2231): platform admins only,
      # checked in the LiveView as for `/editor/backups`.
      live "/editor/backups/settings", BackupSettingsLive, :index
      # The setup wizard (part of #2231): platform admins only, checked in the
      # LiveView as for `/editor/backups`.
      live "/editor/backups/setup", BackupSetupLive, :index
      live "/editor/mail", MailSettingsLive, :index
      # A site's own object storage (#1559). Org-scoped; the operator's `S3_*`
      # storage stays underneath for every site without one.
      live "/editor/site-storage", SiteStorageLive, :index
      # A site's own SMTP relay and From address (#1322). Org-scoped, unlike
      # `/editor/mail` above: that is the operator's relay for every site.
      live "/editor/site-mail", SiteMailLive, :index
      # A site's own single sign-on provider and its verified email domains
      # (#1561). Org-scoped, like `/editor/site-mail`.
      live "/editor/site-sso", SiteSsoLive, :index
      # A site's own Web Push (VAPID) key pair (#1560), generated here.
      live "/editor/site-push", SitePushLive, :index
      # A site's own Meilisearch instance (#1558). Org-scoped; the operator's
      # instance is `MEILI_*` in the environment.
      live "/editor/site-search", SiteSearchLive, :index
      # A site's own AI provider, key and models (#1557). Org-scoped; the
      # operator's AI config (`SEO_MODEL` and friends) stays underneath.
      live "/editor/site-ai", SiteAiLive, :index
      # A site's own human-verification keys for its public forms (#2505).
      # Org-scoped; the operator's `CHALLENGE_*` stays underneath, and is the only
      # one sign-in and registration use.
      live "/editor/human-verification", SiteChallengeLive, :index
      live "/editor/newsletter", NewsletterLive, :index
      # Paid memberships (#337 Phase 2). Instance-wide provider credentials plus
      # per-site tiers, so the page itself gates on `platform_admin?` — see the
      # LiveView's moduledoc.
      live "/editor/billing", BillingLive, :index
      # Compliance & governance dashboard (#352) — audit trail, consent, and
      # point-in-time history per content item.
      live "/editor/governance", GovernanceLive, :index
      live "/editor/governance/:type/:id", GovernanceLive, :show
      live "/editor/forms", FormLive, :index
      # Per-site form settings (#1232): the org-wide embed allowlist (#1131) and
      # the spam keyword list (#477), which had no production-reachable UI
      # (AshAdmin is compiled out under `dev_routes: false`). Declared BEFORE
      # `/editor/forms/:id` so the literal segment wins the match.
      live "/editor/forms/settings", FormSettingsLive, :index
      live "/editor/forms/:id", FormBuilderLive, :edit
      # Funnel definitions (#621, phase 4 of docs/advanced-analytics-plan.md) —
      # admin-only like the rest of this block; the derived report (#622) is
      # editor-visible on the analytics dashboard.
      live "/editor/funnels", FunnelLive, :index
      live "/editor/funnels/:id", FunnelBuilderLive, :edit
      # ActivityPub federation (#967): the gate, the handle, followers, the
      # delivery ledger and the block list. Admin-only, like webhooks.
      live "/editor/federation", FederationLive, :index
      # Content experiments (#982, #499 phase 2) — create against a document,
      # author variants against its block tree, read results, promote a winner.
      # Admin-only: the resources' write policy is OrgAdmin.
      live "/editor/experiments", ExperimentsLive, :index
      live "/editor/experiments/:id", ExperimentLive, :show
      live "/editor/api-keys", ApiKeyLive, :index
      # Which Kiln core this instance runs, and whether upstream has a newer
      # release. Reports only — updating is `mix kiln.update` (see SystemLive).
      live "/editor/system", SystemLive, :index
      # The selected image backend (#1955): its state, its connection, and how
      # much of the site's library it holds. Platform-gated like System.
      live "/editor/system/image-backend", ImageBackendLive, :index

      # Plugin admin panels (D18) — compiled in from each installed plugin's
      # `admin_routes/0`, admin-gated by this live_session like the rest.
      import KilnCMSWeb.PluginRouter
      plugin_admin_routes()
    end

    # Confirm a pending admin allowlist (#2494): a plain POST, so the address
    # checked against the new list is the HTTP request's. Behind the active
    # list (this scope's `:admin_allowlist`); admin-gated by the action's policy.
    post "/editor/admin-allowlist/confirm", AdminAllowlistController, :confirm

    # Where a tab settles when the allowlist refuses its collaboration
    # connection again after a reload (#3941). A static 403 page.
    get "/editor/collaboration-refused", AdminAllowlistController, :collaboration_refused

    # The same for its live connection (#4093), where the socket gate's redirect
    # goes. A static 403 page.
    get "/editor/connection-refused", AdminAllowlistController, :connection_refused

    # Self-service data export (#212). Controller route (file download), gated by
    # the signed-in user loaded in `:browser`; the controller scopes the payload
    # to `current_user`.
    get "/editor/account/export.json", AccountController, :export

    # Governance trail exports (#352) — file downloads, admin-gated in the
    # controller against the `:browser`-loaded user.
    get "/editor/governance/:type/:id/export.json", GovernanceController, :export
    get "/editor/governance/:type/:id/export.csv", GovernanceController, :export_csv
    # Org-wide rather than per item. Three segments against the pair's four, so
    # the router tells them apart on arity and this cannot be read as a content
    # type called "health".
    get "/editor/governance/health.csv", GovernanceController, :export_health_csv

    # Security log download (#2241) - the page's filters as CSV; admin-gated in the
    # controller, which also charges the `:export` budget and caps the rows.
    get "/editor/security-log/export.csv", SecurityLogExportController, :export_csv
    # The instance log's download (#2541): platform-admin-gated in the controller.
    get "/editor/instance-security-log/export.csv",
        SecurityLogExportController,
        :export_instance_csv

    # One local file of a backup (part of #2225): platform-admin-gated in the
    # controller, which also charges the `:export` budget. A POST carrying a
    # one-minute token in its body, never in the path; a GET or HEAD is 405.
    post "/editor/backups/download", BackupDownloadController, :create
    get "/editor/backups/download", BackupDownloadController, :method_not_allowed

    # One backup run's log as text (part of #2230): platform-admin-gated in
    # the controller, refused while the console shares an origin, and charged
    # to the `:export` budget. A GET: it changes nothing, and the path names
    # only the run's id.
    get "/editor/backups/runs/:id/log.txt", BackupLogController, :show

    # Form entries export (#477) — file download, admin-gated in the
    # controller (submissions are visitor-provided data, frequently PII;
    # FormSubmission's own policy is admin-only).
    get "/editor/forms/:id/entries/export.csv", FormEntriesExportController, :export_csv

    # One file attached to a form entry (part of #2263): admin-gated in the
    # controller and by `FormFile`'s own policy.
    get "/editor/forms/:id/entries/:entry_id/files/:file_id", FormFileDownloadController, :show

    # Analytics export (#618, phase 1) — streamed file downloads, editor-gated
    # (not admin-only like governance above: `AnalyticsLive` itself is
    # editor-visible, so this route has to be declared outside `:editor_routes`
    # to be reachable as a controller download while keeping the same tier).
    get "/editor/analytics/export.json", AnalyticsExportController, :export
    get "/editor/analytics/export.csv", AnalyticsExportController, :export_csv

    # The content list as a download (#2293): what `/editor` shows for the same
    # filters, or a selection of its rows. Editor-gated in the controller, which
    # also charges the `:export` budget and answers 413 over the row cap.
    get "/editor/content/export.csv", ContentExportController, :export_csv
    get "/editor/content/export.json", ContentExportController, :export_json

    # The field definitions as a config-sync document (#2288). Admin-gated in
    # the controller and again by `FieldSync.export/1`.
    get "/editor/fields/export.json", FieldSyncController, :export

    # The site's redirects as CSV (part of #2260), the file `/editor/redirects`
    # imports back. Admin-gated in the controller, like the page, and charged
    # to the `:export` budget.
    get "/editor/redirects/export.csv", RedirectExportController, :export_csv

    # XLIFF export for translation vendors (#502) — a file download, so a
    # controller route; editor-gated in the controller for the same reason as
    # the analytics exports above (`TranslationsLive` is editor-visible).
    get "/editor/translations/export.xlf", TranslationsExportController, :export
  end

  # Signed in, but not the console: the allowlist (#2248) leaves these alone.
  # Declared before the delivery catch-alls far below, like the scope above.
  scope "/", KilnCMSWeb do
    pipe_through :browser

    # Signed in, but NOT necessarily an editor — the reader-facing surface (#337
    # Phase 2). Gated at the router rather than per-LiveView, like the editor and
    # admin sessions above.
    ash_authentication_live_session :authenticated_routes,
      # Which kind of host served the page, signed: `/account` lists every
      # site's registrations only on a page a console host served.
      session: {KilnCMSWeb.Plugs.ConsoleHost, :live_session, []},
      on_mount: [
        {KilnCMSWeb.LiveUserAuth, :current_user},
        {KilnCMSWeb.LiveUserAuth, :assign_current_org},
        # The setup page is not served on a tenant site host (#2247): it goes
        # to the main host's before sign-in is asked. After the site is known,
        # whose hook vouches the socket's host.
        {KilnCMSWeb.LiveUserAuth, :second_factor_setup_host},
        {KilnCMSWeb.LiveUserAuth, :live_user_required},
        {KilnCMSWeb.LiveUserAuth, :restore_locale}
      ] do
      live "/account", AccountLive, :show
      # Setting up a second factor (#2247): where a site that requires one
      # sends an account that has none, so open to every signed-in tier. On
      # the main host and console hosts only.
      live "/account/two-factor", TwoFactorSetupLive, :show
    end

    # Member payment handoffs. Plain CSRF-protected posts rather than LiveView
    # events: both end in a redirect to a provider-hosted page on another origin,
    # which a LiveView cannot navigate to. Two segments, so they must be declared
    # before the `/:type/:slug` delivery catch-all far below.
    post "/billing/checkout", BillingController, :checkout
    post "/billing/portal", BillingController, :portal
  end

  # Headless GraphQL — always available; the interactive playground is dev-only
  # (see the `dev_routes` block below).
  #
  # The cost limits (complexity, depth, token count, introspection) are pinned by
  # the pipeline, not set here as options: `KilnCMSWeb.GraphqlLimits` builds the
  # same pipeline for `/ws/gql`, and options can be overridden per request where
  # a pipeline cannot. One definition shared by the forward below, the dev
  # playground and `PageController.gql_get/2` (which re-dispatches GET-based
  # queries to Absinthe).
  @graphql_opts [
    schema: Module.concat(["KilnCMSWeb.GraphqlSchema"]),
    pipeline: {Module.concat(["KilnCMSWeb.GraphqlLimits"]), :plug_pipeline}
  ]

  @doc "Absinthe.Plug options for the `/gql` endpoint (see the forward below)."
  def graphql_opts, do: @graphql_opts

  # GraphiQL playground — dev/CI only (`config :kiln_cms, dev_routes: true` in
  # dev.exs). It MUST be declared before the always-on `/gql` scope below:
  # routes match in declaration order and that scope's `forward "/"` claims
  # every `/gql/*` path, so a playground registered after it was unreachable
  # even in dev. Production keeps the headless `/gql` endpoint only, where
  # `/gql/playground` falls through to Absinthe's JSON 400.
  if Application.compile_env(:kiln_cms, :dev_routes) do
    scope "/gql" do
      pipe_through [:graphql]

      forward "/playground",
              Absinthe.Plug.GraphiQL,
              @graphql_opts ++
                [socket: Module.concat(["KilnCMSWeb.GraphqlSocket"]), interface: :simple]
    end
  end

  scope "/gql" do
    pipe_through [:graphql]

    # A browser landing on the bare endpoint gets the developer docs instead of
    # a 400; GET-based GraphQL queries (`?query=…`) still execute (#319). Exact
    # match only — `/gql/<anything>` still falls through to the forward.
    get "/", KilnCMSWeb.PageController, :gql_get

    forward "/", Absinthe.Plug, @graphql_opts
  end

  # Interactive API docs — Swagger UI over the published OpenAPI spec (issue
  # #37), served only where `config :kiln_cms, :api_docs` is on: off in
  # production by default since #567. Registered BEFORE the `/api/json`
  # catch-all forward below so the forward can't shadow `/swaggerui`.
  scope "/api/json" do
    pipe_through :swagger_ui

    forward "/swaggerui", OpenApiSpex.Plug.SwaggerUI,
      path: "/api/json/open_api",
      # Nonce the inline boot script so it runs under the strict `script-src`.
      csp_nonce_assign_key: %{script: :swagger_script_nonce},
      default_model_expand_depth: 4
  end

  # Headless JSON:API. The OpenAPI spec the router itself serves at
  # `/api/json/open_api` follows the same `:api_docs` flag as the explorer
  # above (#567); the content routes are unaffected.
  scope "/api/json" do
    pipe_through [:api, :ash_json_api, :public_cache]

    forward "/", KilnCMSWeb.AshJsonApiRouter
  end

  # Headless sign-in: POST credentials, receive a bearer token (issue #37).
  #
  # `/sign_in/verify` is the headless mirror of `/sign-in/verify` (#726): a 2FA
  # account's password alone gets a pending token here, not a JWT, and the code
  # is redeemed at the second route. Same `:auth` bucket, and the code itself is
  # charged the per-account second-factor budget the browser prompt charges.
  #
  # Behind the admin allowlist (#2248) on the sign-in surface: it exchanges a
  # password for a token with the account's full role, so it follows the same
  # "Also restrict sign-in" setting as `/sign-in` (#2493).
  scope "/api/auth", KilnCMSWeb do
    pipe_through [:sign_in_allowlist_api, :api_auth]

    post "/sign_in", ApiAuthController, :sign_in
    post "/sign_in/verify", ApiAuthController, :verify
    # Headless account recovery (#2511): asks for a reset, magic-link or
    # unlock mail; answers 202 for every address. Redeeming stays in the
    # browser.
    post "/recovery", ApiAuthController, :recovery
  end

  # Monitoring endpoints: an administrator's JWT or API key, behind the
  # host site's admin allowlist (first, as on the headless sign-in, so an
  # off-list caller learns nothing about its credential), on `:api`'s bucket.
  #
  #   * Security posture (#2521), a site administrator's: the checks behind it
  #     run at most once per site and scope set every 30 s per node
  #     (`KilnCMS.Security.Posture.snapshot/2`).
  #   * Plugin health (#2571), a platform administrator's: read from this
  #     node's cache only, never asking hex.pm or the notices feed. The POST
  #     (#3136) is what fills that cache: it starts a forced check on the
  #     node that answers, floored at once a minute, and does not wait.
  scope "/api/security", KilnCMSWeb do
    pipe_through [:admin_allowlist_api, :no_store, :api]

    get "/posture", SecurityPostureController, :show
    get "/plugin-health", PluginHealthController, :show
    post "/plugin-health/check", PluginHealthController, :check
  end

  # A drafts-only key exchanging itself for a fresh one (ADR 0012). On the
  # `:auth` bucket, not `:api`'s: it issues a credential. No bearer/actor plugs —
  # the controller authenticates the key itself, so a refused key can be checked
  # for reuse after rotation (`KilnCMS.Accounts.ApiKeyReuse`).
  scope "/api/keys", KilnCMSWeb do
    pipe_through :api_auth

    post "/rotate", ApiKeyRotationController, :rotate
  end

  # The updater (ADR 0121): read and claim the open upgrade request, write a
  # report. Deliberately NOT behind the admin allowlist: the updater runs on
  # the host and calls the site's public address, and its credential has
  # networks of its own (`allowed_cidrs`). `:no_store` first, so the 401 and
  # the 429 carry it too. No cross-origin access: `KilnCMSWeb.Plugs.ApiCORS`
  # leaves `/api/updater` alone.
  scope "/api/updater", KilnCMSWeb do
    pipe_through [:no_store, :updater]

    get "/request", UpdaterController, :show
    post "/request/claim", UpdaterController, :claim
    post "/reports", UpdaterController, :report
  end

  # MCP server for LLM authoring clients (docs/mcp.md). The tool list comes
  # from `config :kiln_cms, :mcp_tools` (compile-time, like `:content_domains`
  # in the GraphQL schema/JSON:API router) so a downstream project can expose
  # tools for its own content domain without editing the core router. Names
  # must match a `tools` block on a configured Ash domain — the core set lives
  # on `KilnCMS.CMS`. Authoring tools need a `:read_write` key on an editor
  # account; publishing/deleting are deliberately not exposed (drafts go
  # through the human review workflow).
  @mcp_tools Application.compile_env!(:kiln_cms, :mcp_tools)
  @mcp_instructions KilnCMSWeb.Mcp.ToolDefinitions.instructions()

  scope "/mcp" do
    pipe_through :mcp

    # `instructions` and the definition transformer tell the client that
    # record text is data and which tools change the public site at once
    # (`KilnCMSWeb.Mcp.ToolDefinitions`). Advice, not a control: the
    # policies are the control.
    forward "/", AshAi.Mcp.Router,
      tools: @mcp_tools,
      protocol_version_statement: "2024-11-05",
      otp_app: :kiln_cms,
      instructions: @mcp_instructions,
      tool_definition_transformer: &KilnCMSWeb.Mcp.ToolDefinitions.transform/3,
      # A cap on what one call filters and sorts by.
      tool_argument_transformer: &KilnCMSWeb.Mcp.ArgumentLimit.check/3
  end

  # The running schema for GraphQL codegen: public where introspection is on,
  # API-key-only where it is off (production). The OpenAPI document's
  # equivalent rule lives in `KilnCMSWeb.Plugs.ApiDocs`.
  scope "/api", KilnCMSWeb do
    pipe_through :api_spec

    get "/graphql/schema.graphql", ApiSpecController, :graphql_sdl
  end

  # Exchange a passphrase for a grant token (#496). Its own scope so it carries
  # the tight `:unlock` bucket rather than the API's generous one — this endpoint
  # is the guessing surface for a shared secret, and the rate limit is the only
  # thing bounding it (there is no account to lock out).
  scope "/api", KilnCMSWeb do
    pipe_through [:api, :content_unlock]

    post "/content/:type/:slug/unlock", ArtifactController, :unlock
  end

  # Media upload API. Its own scope for its own bucket: every request here is a
  # sniff + strip + store (+ a download, for an import), far costlier than a
  # read, so it gets a far smaller budget than `:api`'s. `POST /api/media`'s
  # body is left unread by the endpoint and parsed by the controller only
  # after the caller is authenticated and authorized — see
  # `KilnCMSWeb.Plugs.MultipartParser` and the controller's moduledoc.
  scope "/api/media", KilnCMSWeb do
    pipe_through [:api, :media_upload]

    post "/", MediaUploadController, :create
    post "/import-url", MediaUploadController, :import_url
    post "/uploads", MediaUploadController, :begin_direct
    post "/uploads/complete", MediaUploadController, :complete_direct
  end

  # Hybrid search (keyword + semantic RRF, reranked when enabled) — not
  # expressible as one Ash action, so it gets a thin controller (roadmap #4).
  # And the site's link-preview defaults (#2577): name, X handle, default share
  # image, the values its public `<head>` already carries. Their own scope for
  # `:public_cache`: both are actorless (#1013 for search), so the anonymous
  # answer is the same for everyone at this URL. Declared before the scope
  # below; the paths do not overlap.
  scope "/api", KilnCMSWeb do
    pipe_through [:api, :public_cache]

    get "/search", SearchApiController, :index
    get "/site", SiteController, :show
  end

  # The reads that render a draft for a preview token (#1887), in their own
  # scope for `:preview_grant`: the fired-artifact read, and the visual-editing
  # bridge's annotated read (#355) — the live working copy, stega-annotated so
  # an external front end's overlay maps a rendered value back to its Kiln
  # field; draft-visible to a token or an editor/admin API key, `no-store`,
  # per-actor. Declared before the scope below; the paths do not overlap.
  scope "/api", KilnCMSWeb do
    pipe_through [:api, :preview_grant]

    get "/content/:type/:slug", ArtifactController, :show
    get "/visual-editing/:type/:slug", VisualEditingController, :show
  end

  # The change feed over SSE (#2275): the site's published / updated /
  # withdrawn events as they happen, anonymous visibility whoever calls, with
  # `Last-Event-ID` resume through the sync cursor. KilnCMSWeb.FeedStream.
  scope "/api", KilnCMSWeb do
    pipe_through :feed

    get "/feed", ChangeFeedController, :stream
  end

  # Headless delivery of fired artifacts (Kiln v2 — D9). The v2 content API serves
  # immutable per-surface artifacts, not the raw editable block tree.
  scope "/api", KilnCMSWeb do
    pipe_through :api

    # Collection view as of a date (#338 phase 2): which documents were
    # published at that instant, reconstructed from version history.
    get "/content/:type", ArtifactController, :index_point_in_time

    # Embedding-driven related content (#339 phase 2): published documents
    # semantically closest to this one.
    get "/content/:type/:slug/related", RelatedController, :show

    # Whether the places a published document gives opening hours for are open at
    # this moment, which nothing cached can say.
    get "/content/:type/:slug/open-now", OpenNowController, :show

    # Mint a short-lived, read-only preview link for one draft — keyed by id,
    # not slug: it names one record, the one `GET /preview/:token` redeems.
    # Authenticated (an editor's key or bearer token); see PreviewTokenController.
    post "/content/:type/:id/preview-token", PreviewTokenController, :create

    # Version history (editor-tier, authenticated only): a document's revisions,
    # one revision with its folded snapshot, and restore. Keyed by the record's
    # id rather than its slug — a slug is per-locale and can change, a document's
    # history cannot. 401 without a credential; 404 to anyone the version
    # policies deny.
    get "/content/:type/:id/revisions", RevisionController, :index
    get "/content/:type/:id/revisions/:version_id", RevisionController, :show
    post "/content/:type/:id/revisions/:version_id/restore", RevisionController, :restore

    # Delta sync (Contentful-style): the public corpus once, then upserts and
    # tombstones since a signed cursor — so a mirror can see what was taken
    # down, which `filter[updated_at][gt]` never could. KilnCMS.Firing.Sync.
    get "/sync", SyncController, :index

    # Locale discovery — lets a headless consumer build a locale switcher /
    # hreflang set without hard-coding the site's configured languages.
    get "/locales", LocalesController, :index

    # JSON Schema for this site's delivery payloads (#430): the block union and
    # one document schema per content type, so a typed client generates against
    # the live schema instead of a vendored copy. Per-org, because dynamic types
    # and custom fields are.
    get "/schema", SchemaController, :show

    # Editor-managed navigation (#466): the menu list, and one resolved menu
    # tree with live URLs and unpublished targets omitted. Static segment first
    # so `/menus` can't be swallowed by the `/:key` fetch.
    get "/menus", MenuController, :index
    get "/menus/:key", MenuController, :show

    # Path resolution for headless routing: what lives at this URL — published
    # content ("ok"), a pathauto redirect ("moved", 301 it yourself), or 404.
    get "/resolve", ResolveController, :show

    # Admin-defined form schemas, for headless frontends hydrating
    # `data-kiln-form` placeholders (submissions POST via :public_form below).
    get "/forms/:slug", FormController, :schema

    # RAG "ask your content" (#339): retrieval over published content + cited
    # sources, with an optional (config-gated) generated answer.
    get "/ask", AskController, :ask

    # Signed / provenance-verified content (#340). C2PA-*style* detached
    # manifests over fired artifacts; all 404 when provenance is switched off.
    # `public-key` is registered before the `:type/:slug` pattern (different
    # arity — no shadowing, but kept first for clarity). `verify/:type/:slug`
    # (#1929) goes first too: a document whose slug is `verify` would
    # otherwise match `:type/:slug/verify` with its type in the slug's place.
    get "/provenance/public-key", ProvenanceController, :public_key
    get "/provenance/verify/:type/:slug", ProvenanceController, :status
    get "/provenance/:type/:slug", ProvenanceController, :manifest
    get "/provenance/:type/:slug/verify", ProvenanceController, :verify
  end

  # Embeddable form: the iframe document a third-party site frames via
  # `/embed.js`. Its own pipeline so it can serve a framing-friendly CSP.
  scope "/", KilnCMSWeb do
    pipe_through :form_embed

    get "/forms/:slug/embed", FormController, :embed
  end

  # Public form submissions (on-site form-encoded + headless JSON).
  scope "/", KilnCMSWeb do
    pipe_through :public_form

    post "/forms/:slug", FormController, :submit
    post "/api/forms/:slug", FormController, :submit_json
  end

  scope "/preview", KilnCMSWeb do
    pipe_through :preview

    get "/:token", PreviewController, :show
  end

  # Shared human view of a token preview — external stakeholders without an
  # editor account join the same presence/cursor session as the editor
  # pop-out (#379).
  scope "/preview", KilnCMSWeb do
    pipe_through [:browser, :preview_page]

    # `:assign_current_org` so the preview resolves the tenant it is served from
    # (#563) — without it the LiveView has no `:current_org` assign and any
    # `Tenant.current_org_id/1` reached from it raises rather than silently
    # reading the default org.
    live_session :token_preview,
      on_mount: [{KilnCMSWeb.LiveUserAuth, :assign_current_org}] do
      # The site as of a content release (#500 phase 2). Declared FIRST so its
      # literal "release" segment is tried before the sibling's `:token`
      # wildcard, which would otherwise swallow `/preview/release/live`.
      live "/release/:token", ReleasePreviewLive, :show
      live "/:token/live", TokenPreviewLive, :show
    end
  end

  # Public newsletter subscribe/confirm/unsubscribe — authorized by an opaque
  # per-subscriber token, not a session. Uses the CSRF-free :public_form pipeline
  # so the RFC 8058 one-click `List-Unsubscribe-Post` POST works from mail
  # clients (and so a fired artifact, which can't carry a CSRF token, can host
  # the sign-up form).
  scope "/newsletter", KilnCMSWeb do
    pipe_through :public_form

    # POST only: sign-up mails a confirmation link, so a GET must never reach it
    # (a link prefetcher would otherwise mail whatever address was in the query
    # string). The row it creates is `:pending` and receives nothing until the
    # address owner clicks that link.
    post "/subscribe", NewsletterController, :subscribe

    # GET renders a confirmation page (no state change); POST performs the
    # unsubscribe (the RFC 8058 one-click lands here). Separate actions per verb,
    # so a GET can never mutate.
    get "/unsubscribe/:token", NewsletterController, :unsubscribe_form
    post "/unsubscribe/:token", NewsletterController, :unsubscribe
  end

  # Double-opt-in confirmation (#1664). Split by verb like unsubscribe: the GET
  # the email links to renders a one-button page and changes nothing, so a link
  # prefetcher can't complete an opt-in nobody clicked; the POST confirms.
  # Under `:browser` rather than `:public_form` — the page renders in the site's
  # own chrome and the POST is CSRF-protected, since (unlike unsubscribe's RFC
  # 8058 one-click) no mail client ever posts here. Same `:form` bucket.
  scope "/newsletter", KilnCMSWeb do
    pipe_through [:browser, :newsletter_confirm]

    get "/confirm/:token", NewsletterController, :confirm_form
    post "/confirm/:token", NewsletterController, :confirm
  end

  # Inbound payment-provider webhooks (#337 Phase 2). POST only — there is no GET
  # here at all, so the newsletter's "a GET can never mutate" property holds
  # trivially. 404s entirely when billing isn't configured, so an unconfigured
  # instance doesn't confirm the route exists (the ProvenanceController posture).
  scope "/billing", KilnCMSWeb do
    pipe_through :provider_webhook

    post "/webhooks/stripe", BillingWebhookController, :stripe
  end

  # Public SEO files + health probe. Rate-limited (`:probe`) so an unauthenticated
  # flood can't hammer the `/up` DB check or sitemap table scan.
  scope "/", KilnCMSWeb do
    pipe_through :probe

    get "/sitemap.xml", SitemapController, :index
    # Google News sitemap (#2045): `NewsArticle` types, last 48 hours.
    get "/news-sitemap.xml", NewsSitemapController, :index
    get "/robots.txt", SitemapController, :robots

    # Where to report a vulnerability in this site (RFC 9116, #1873). Per-org,
    # from `/editor/security-txt`; 404 until a contact is set. The legacy
    # top-level path redirects (RFC 9116 §3) rather than serving a second copy.
    get "/.well-known/security.txt", SecurityTxtController, :show
    get "/security.txt", SecurityTxtController, :legacy

    # The site's IndexNow key (#2257): 404 unless the site turned it on at
    # `/editor/indexnow`. Submissions name it as their `keyLocation`.
    get "/indexnow.txt", IndexNowController, :show

    # LLM content index (llmstxt.org convention) — the GEO analogue of the sitemap.
    get "/llms.txt", LlmsController, :index

    # Syndication (#486). Site-wide, then one per content type at its own public
    # prefix (`/blog/feed.xml`). The per-type routes are a `:plural` wildcard
    # rather than generated routes because dynamic types (D17) are data, not
    # compile-time — the controller resolves the segment against the org's
    # syndicated types and 404s anything else. Under `:probe` with the sitemap
    # for the same reason: an unauthenticated fetch that scans published rows.
    get "/feed.xml", FeedController, :index
    get "/feed.json", FeedController, :index_json
    get "/:plural/feed.xml", FeedController, :type
    get "/:plural/feed.json", FeedController, :type_json

    # Segment feeds (#720). A `<category>` element is only useful if there is a
    # feed narrow enough to act on, so a type's feed also comes scoped to one
    # category or one tag. `/tags/` matches the calendar's tag route, which the
    # delivery site already links.
    #
    # `/<locale>/feed.xml` needs no route of its own: `KilnCMSWeb.Plugs.SetLocale`
    # strips a supported-locale prefix before the router runs, so it arrives here
    # as plain `/feed.xml` with the locale on the conn — the same mechanism that
    # serves every other delivery URL in every locale off one set of routes.
    get "/:plural/category/:slug/feed.xml", FeedController, :category
    get "/:plural/category/:slug/feed.json", FeedController, :category_json
    get "/:plural/tags/:tag/feed.xml", FeedController, :tag
    get "/:plural/tags/:tag/feed.json", FeedController, :tag_json

    # iCalendar for event-shaped types (#480). Same `:plural` wildcard and the
    # same reason: which types have a calendar is data (a type carrying a
    # `datetime_range` field), not a compile-time fact. The document route is
    # `/<plural>/<slug>/calendar.ics` rather than a `.ics` suffix on the page
    # URL, so it cannot collide with a slug that happens to end in `.ics`.
    get "/calendar.ics", CalendarController, :index
    get "/:plural/calendar.ics", CalendarController, :type
    get "/:plural/tags/:tag/calendar.ics", CalendarController, :tag
    get "/:plural/:slug/calendar.ics", CalendarController, :show

    # The JSON "what's on" index (#766) — the machine-readable twin of the HTML
    # one at `/<plural>`, which needs no route of its own because `/:slug` in the
    # delivery scope already owns single-segment paths (see
    # `ContentController.show_page/2`). Two segments, like `calendar.ics`, so it
    # cannot be shadowed by — or shadow — a document whose slug ends in `.json`.
    # Under `:probe` with the feeds and calendars for the same reason: an
    # unauthenticated fetch that reads published rows.
    get "/:plural/index.json", EventIndexController, :index

    # Web app manifest for the installable editor PWA (#65). Per-org, so it's a
    # controller rather than a `priv/static` file. Unauthenticated by necessity
    # (the browser fetches it as a page subresource) and cheap — a cached
    # branding lookup — so `:probe` is the right ceiling.
    get "/manifest.webmanifest", ManifestController, :show

    # The service worker's offline fallback (#629). Was `priv/static/offline.html`
    # and is now per-org for the same reason the manifest is: a white-labelled
    # site should not show the KilnCMS mark the moment the network drops. Same
    # ceiling, and the same one-segment placement — declared here, ahead of the
    # `[:browser, :delivery]` content scopes, so a document could not shadow it.
    #
    # The `.html` is kept from the static path it replaces: an already-installed
    # service worker precached that exact URL, and keeping it means those clients
    # resolve rather than 404 until they update.
    get "/offline.html", OfflineController, :show

    # ActivityPub discovery (#491). Unauthenticated machine fetches of per-org
    # documents — the same shape as the manifest above, so the same ceiling.
    # All four 404 unless federation is on for both the deployment and the site.
    #
    # A single fixed `/actor` rather than Mastodon's `/users/:name`: a Kiln site
    # is one publication, not a user directory, and a fixed path cannot be
    # shadowed by a content type whose plural happens to collide. Declared here,
    # ahead of the `[:browser, :delivery]` content scopes, so it wins outright.
    get "/.well-known/webfinger", FederationController, :webfinger
    get "/actor", FederationController, :actor
    get "/actor/outbox", FederationController, :outbox
    get "/actor/followers", FederationController, :followers

    # Every activity this site delivers carries an object id under this path.
    # An id that does not dereference is a broken post on the receiving side —
    # Mastodon re-resolves objects on refresh and to confirm a Delete.
    get "/ap/object/:id", FederationController, :object
    # A document withdrawn and published again federates under a suffixed id
    # (#3712): Mastodon refuses a `Create` of an object URI it tombstoned.
    get "/ap/object/:id/:suffix", FederationController, :object

    # NB `GET /live` (DB-free liveness, #816) is answered by the endpoint plug
    # `KilnCMSWeb.Plugs.Liveness` BEFORE the router — deliberately, so it never
    # reaches SetTenant's host resolution (a DB read). It is not a route here.
    #
    # Readiness: 200 only when the database is also reachable, else 503 — for the
    # load balancer / uptime monitor deciding whether to route traffic here.
    get "/up", HealthController, :show
    # Readiness probe with DB + Oban queue-depth payload for monitoring.
    get "/ready", HealthController, :ready
  end

  # The ActivityPub inbox. Its own scope so it can skip `:accepts` and CSRF —
  # see the `:activitypub_inbox` pipeline.
  scope "/", KilnCMSWeb do
    pipe_through :activitypub_inbox

    post "/actor/inbox", FederationController, :inbox
  end

  scope "/", KilnCMSWeb do
    pipe_through :browser

    # `/` itself lives in the delivery scope below (`ContentController.home/2`):
    # a published Home page is served there, with the site's code injection.
    # Served summary of the headless API surfaces — the header/footer
    # "GraphQL" / "JSON:API" links land here instead of on raw endpoints (#319).
    get "/developers", PageController, :developers
    # Where the console's role guards send someone who lacks the role a page
    # needs (#2143, `KilnCMSWeb.AccessDenied`). A 403 page, not a redirect.
    get "/access-denied", PageController, :access_denied
    # Exact match: the JSON:API forward and nested API routes stay unchanged.
    get "/api", PageController, :api
    # UI locale switcher — persists the chosen locale in the session.
    get "/locale/:locale", LocaleController, :update
  end

  # Signing out is never gated: giving up access is always allowed (#2248).
  # Its own scope, ahead of the gated one below, which keeps every option it had.
  scope "/", KilnCMSWeb do
    pipe_through :browser_auth

    # Two routes, not one: a `DELETE` to the controller *and* a `live` route in
    # its own `live_session`. The second is easy to miss and is joinable at the
    # channel with a scraped session blob like any other, so it needs the same
    # wrapper as the token pages below (#701).
    #
    # `layout:` / `on_mount:` / `overrides:` mirror the token routes below: this
    # route defaulted `overrides:` to the library's `Default`, so Kiln's
    # `SignOutLive` / `Components.SignOut` overrides never applied and the page
    # shipped the library's `dark:` classes instead of Kiln's `data-theme` ones,
    # and it drew no white-label banner (#884).
    sign_out_route AuthController, "/sign-out",
      live_view: KilnCMSWeb.SignOutLive,
      layout: {KilnCMSWeb.Layouts, :auth},
      on_mount: [{KilnCMSWeb.LiveUserAuth, [:restore_locale, :assign_current_org]}],
      overrides: [KilnCMSWeb.AuthOverrides]
  end

  # Every sign-in route, behind the admin allowlist (#2248): an outsider reaches
  # no password form, magic link, passkey, single sign-on, second factor, reset
  # or invitation — unless the site turned "Also restrict sign-in" off (#2493).
  # Each live session here declares `:gated_sign_in`, the same choice for joins.
  #
  # `:no_store` because these pages are per-browser: the sign-in page's
  # LiveView session in the HTML carries the browser's known-device cookie
  # (`KilnCMSWeb.KnownDeviceCookie`), encrypted, and no cache may keep a copy.
  scope "/", KilnCMSWeb do
    pipe_through [:sign_in_allowlist, :browser_auth, :no_store]

    # Passkey (WebAuthn) sign-in ceremony (#331) — JSON two-step driven by
    # progressive-enhancement JS on /sign-in; same :auth rate limit + CSRF.
    # Registered BEFORE auth_routes: its catch-all under /auth would shadow
    # these paths otherwise.
    post "/auth/passkey/options", PasskeyController, :options
    post "/auth/passkey/verify", PasskeyController, :verify
    # A site's own single sign-on provider (#1561). Before `auth_routes` for
    # the same reason as the passkey routes above.
    get "/auth/site-sso", SiteSsoController, :request
    get "/auth/site-sso/callback", SiteSsoController, :callback

    # A site invitation's link (#2135). Under `/auth` so it can never shadow a
    # site's content (`auth` is already a reserved path segment), and before
    # `auth_routes` for the same reason as the routes above. Anonymous by
    # necessity — the invitee may have no account yet; the emailed token is the
    # credential, and every write the page makes is a system-only action that
    # checks it. Opening the page only peeks at the token; nothing is consumed
    # until a button is pressed. `invite_token` is in `:filter_parameters`,
    # which keeps it out of the logged params map; the request line logs the
    # path with the token as `[FILTERED]` (`KilnCMSWeb.RequestRedaction`, #2449).
    live_session :invitation,
      layout: {KilnCMSWeb.Layouts, :auth},
      session: {KilnCMSWeb.AdminAllowlist, :live_session, []},
      on_mount: [
        {KilnCMSWeb.AdminAllowlist, :gated_sign_in},
        {KilnCMSWeb.LiveUserAuth, [:restore_locale, :assign_current_org]}
      ] do
      live "/auth/invite/:invite_token", InviteLive, :show
    end

    # The sign-in unlock link (#2250): a plain form that asks for one, and the
    # emailed link's page. Before `auth_routes` for the same reason as the
    # routes above. Opening the link spends nothing (a mail scanner may follow
    # it); only the POST redeems. `unlock_token` is in `:filter_parameters`,
    # and the request line logs the path with it as `[FILTERED]` (#2449).
    get "/sign-in/unlock", SignInUnlockController, :new
    post "/sign-in/unlock", SignInUnlockController, :create
    get "/auth/unlock/:unlock_token", SignInUnlockController, :show
    post "/auth/unlock/:unlock_token", SignInUnlockController, :redeem

    auth_routes AuthController, KilnCMS.Accounts.User, path: "/auth"

    # Second-factor (TOTP) prompt after the first factor for a 2FA-enabled
    # account (#331). Gated by the signed :pending_2fa session token, not a login.
    get "/sign-in/verify", TwoFactorController, :new
    post "/sign-in/verify", TwoFactorController, :create
    # The same prompt answered with a passkey (#2247): a JSON two-step like
    # `/auth/passkey/*`, gated by the same `:pending_2fa` token, and completing
    # the sign-in the first factor started rather than starting one.
    post "/sign-in/verify/passkey/options", TwoFactorController, :passkey_options
    post "/sign-in/verify/passkey", TwoFactorController, :passkey_verify

    # Show the registration link/route only when open self-registration is
    # enabled (the default). Set `config :kiln_cms, :registration_enabled, false`
    # for invite-only mode — the registration *action* is also gated, so this
    # just hides the UI affordance. (See KilnCMS.Accounts.Validations.RegistrationEnabled.)
    # `layout:` + `:assign_current_org` give the auth pages white-label branding
    # (#48): the AshAuthentication `Components.Banner` overrides are compile-time
    # literals, so `Layouts.auth/1` draws the per-org logo and site name instead.
    # `:assign_current_org` resolves from the socket host and needs no user.
    # `LiveUserAuth` is listed ONCE, with its steps as a list, on every route
    # macro in this scope: the macros de-duplicate `on_mount` by module, so
    # separate entries kept only the first and these pages never assigned
    # `:current_org` (see `KilnCMSWeb.AuthPageOnMountTest`).
    # `live_view:` is `KilnCMSWeb.SignInLive` — the library's page with the
    # socket's client address attached, because the sign-in submit is a LiveView
    # event and so passes none of this pipeline's plugs, `:auth` included (#715).
    if Application.compile_env(:kiln_cms, :registration_enabled, true) do
      sign_in_route register_path: "/register",
                    reset_path: "/reset",
                    auth_routes_prefix: "/auth",
                    live_view: KilnCMSWeb.SignInLive,
                    layout: {KilnCMSWeb.Layouts, :auth},
                    on_mount: [
                      {KilnCMSWeb.AdminAllowlist, :gated_sign_in},
                      {KilnCMSWeb.LiveUserAuth,
                       [:restore_locale, :assign_current_org, :live_no_user]}
                    ],
                    overrides: [KilnCMSWeb.AuthOverrides]
    else
      sign_in_route reset_path: "/reset",
                    auth_routes_prefix: "/auth",
                    live_view: KilnCMSWeb.SignInLive,
                    layout: {KilnCMSWeb.Layouts, :auth},
                    on_mount: [
                      {KilnCMSWeb.AdminAllowlist, :gated_sign_in},
                      {KilnCMSWeb.LiveUserAuth,
                       [:restore_locale, :assign_current_org, :live_no_user]}
                    ],
                    overrides: [KilnCMSWeb.AuthOverrides]
    end

    # `live_view:` on these three is the #701 fix, and it is the same move
    # `sign_in_route` above already makes for a different reason. `layout:` and
    # `on_mount:` here are the *route's*, and a url-less join matches no route,
    # so it skips both — including `:assign_current_org`, which is what leaves
    # the page rendering the default org's name and logo on a tenant host.
    # Pointing at a Kiln wrapper puts these views under
    # `use KilnCMSWeb, :live_view` and so under `KilnCMSWeb.LiveRouteGuard`
    # (#688), which refuses that join outright. See `KilnCMSWeb.AuthLive`.
    reset_route auth_routes_prefix: "/auth",
                live_view: KilnCMSWeb.ResetLive,
                layout: {KilnCMSWeb.Layouts, :auth},
                on_mount: [
                  {KilnCMSWeb.AdminAllowlist, :gated_sign_in},
                  {KilnCMSWeb.LiveUserAuth, [:restore_locale, :assign_current_org]}
                ],
                overrides: [KilnCMSWeb.AuthOverrides]

    confirm_route KilnCMS.Accounts.User, :confirm_new_user,
      auth_routes_prefix: "/auth",
      live_view: KilnCMSWeb.ConfirmLive,
      layout: {KilnCMSWeb.Layouts, :auth},
      on_mount: [
        {KilnCMSWeb.AdminAllowlist, :gated_sign_in},
        {KilnCMSWeb.LiveUserAuth, [:restore_locale, :assign_current_org]}
      ],
      overrides: [KilnCMSWeb.AuthOverrides]

    magic_sign_in_route(KilnCMS.Accounts.User, :magic_link,
      auth_routes_prefix: "/auth",
      live_view: KilnCMSWeb.MagicSignInLive,
      layout: {KilnCMSWeb.Layouts, :auth},
      on_mount: [
        {KilnCMSWeb.AdminAllowlist, :gated_sign_in},
        {KilnCMSWeb.LiveUserAuth, [:restore_locale, :assign_current_org]}
      ],
      overrides: [KilnCMSWeb.AuthOverrides]
    )
  end

  # Dev-only browser tooling (LiveDashboard, Swoosh mailbox preview, AshAdmin).
  # Registered BEFORE the public content delivery routes below so the
  # single/two-segment `/:type/:slug` and `/:slug` catch-alls can't shadow these
  # paths in development. The blocks are compile-gated to `dev_routes`, so
  # production routing is unaffected.
  if Application.compile_env(:kiln_cms, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser_dev_tools

      live_dashboard "/dashboard", metrics: KilnCMSWeb.Telemetry
    end
  end

  # The Swoosh mailbox has a flag of its own as well as `dev_routes` (#1314):
  # the browser E2E suite (config/e2e.exs) needs to read what the server SENT
  # — a comment `@mention` proves itself by the email it produced — and
  # `dev_routes` would drag AshAdmin's actor picker, LiveDashboard and the
  # GraphQL playground into that server for nothing. Still unauthenticated,
  # still compile-time, and `KilnCMS.Application` refuses it in :prod alongside
  # `dev_routes`.
  if Application.compile_env(:kiln_cms, :dev_routes, false) or
       Application.compile_env(:kiln_cms, :mailbox_preview, false) do
    scope "/dev" do
      pipe_through :browser_dev_tools

      forward "/mailbox", Plug.Swoosh.MailboxPreview

      # Which checkout and database this server is actually running (#1353):
      # the Playwright harness refuses a reused server whose root is a
      # different worktree's — the orphan-server trap where every spec fails
      # at sign-in. Same compile-time gating and :prod refusal as the mailbox.
      forward "/e2e-identity", KilnCMSWeb.Plugs.E2EIdentity

      # Turns the CRDT co-editing prototype on for the one spec that drives
      # it (e2e/tests/collab.spec.js); the rest of the suite stays on the
      # solo editor production runs. Same gating and :prod refusal.
      forward "/e2e-collab", KilnCMSWeb.Plugs.E2ECollab

      # Adds a second content locale for the one spec that translates
      # (e2e/tests/field_localization.spec.js); the rest of the suite stays
      # single-locale. Same gating and :prod refusal.
      forward "/e2e-locales", KilnCMSWeb.Plugs.E2ELocales

      # Marks core block fields shared / fallback per locale (#2270) for the
      # block cases of that spec; the site configures none otherwise.
      # Same gating and :prod refusal.
      forward "/e2e-block-fields", KilnCMSWeb.Plugs.E2EBlockFields

      # Puts the admin allowlist and the trusted proxies in force for the one
      # spec that is refused by it (e2e/tests/refused_live_connection.spec.js).
      # Same gating and :prod refusal.
      forward "/e2e-allowlist", KilnCMSWeb.Plugs.E2EAllowlist
    end
  end

  if Application.compile_env(:kiln_cms, :dev_routes) do
    import AshAdmin.Router

    scope "/admin" do
      pipe_through :browser_dev_tools

      # Default the AshAdmin actor to the signed-in user so policy-driven admin
      # actions reflect real RBAC (issue #24). The `session:` MFA forwards the
      # AshAuthentication session into AshAdmin's live_session; the actor itself
      # is resolved by `KilnCMSWeb.AshAdmin.ActorPlug` (config/dev.exs).
      ash_admin "/", session: {KilnCMSWeb.AshAdmin.ActorPlug, :admin_session, []}
    end
  end

  # The public join page (#337 Phase 2) — where the paywall CTA sends a reader.
  # Anonymous-tolerant: someone who hasn't signed up yet must be able to see what
  # is on offer. Registered BEFORE the delivery catch-alls below, or `/:slug`
  # would swallow it.
  scope "/", KilnCMSWeb do
    pipe_through [:browser, :delivery]

    ash_authentication_live_session :member_public_routes,
      on_mount: [
        {KilnCMSWeb.LiveUserAuth, :current_user},
        {KilnCMSWeb.LiveUserAuth, :assign_public_org},
        # A signed-in account held for a second factor goes to set one up
        # (#2247); anonymous visitors are untouched.
        {KilnCMSWeb.LiveUserAuth, :second_factor},
        {KilnCMSWeb.LiveUserAuth, :restore_locale}
      ] do
      live "/membership", MembershipLive, :index
    end
  end

  # Plugin public pages (D18) — compiled in from each installed plugin's
  # `public_routes/0`. Registered BEFORE the delivery catch-alls below, so a
  # plugin path (e.g. /book) can't be shadowed by a content slug. Anonymous:
  # `:current_user` assigns the user when present but requires nothing.
  scope "/" do
    pipe_through :browser

    ash_authentication_live_session :plugin_public_routes,
      on_mount: [
        {KilnCMSWeb.LiveUserAuth, :current_user},
        {KilnCMSWeb.LiveUserAuth, :assign_public_org},
        # A signed-in account held for a second factor goes to set one up
        # (#2247); anonymous visitors are untouched.
        {KilnCMSWeb.LiveUserAuth, :second_factor},
        {KilnCMSWeb.LiveUserAuth, :restore_locale}
      ] do
      import KilnCMSWeb.PluginRouter
      plugin_public_routes()
    end
  end

  # Plugin plug routes (#2272) — compiled in from each installed plugin's
  # `plug_routes/0`. Registered BEFORE the delivery catch-alls below, for the
  # same reason as the public routes above. No `:browser`: see the pipeline.
  scope "/" do
    pipe_through :plugin_endpoint

    import KilnCMSWeb.PluginRouter
    plugin_plug_routes()
  end

  # Document downloads (#481) and A/V playback (#494) — anonymous-tolerant
  # like the rest of public delivery (`:browser`'s `load_from_session`
  # resolves `current_user` when a session cookie is present, without
  # requiring one), but registered here, BEFORE the `/:slug` catch-all below,
  # so `/media/<id>/download` can't be shadowed by it.
  scope "/", KilnCMSWeb do
    pipe_through [:browser, :delivery]

    get "/media/:id/download", MediaDownloadController, :show
    # Inline, Range-capable playback — the `src` of every video/audio block
    # and of their caption `<track>`. Same authorization as the download.
    get "/media/:id/stream", MediaDownloadController, :stream
  end

  # On-the-fly image transforms. Registered before the `/:slug` catch-alls
  # like the download routes, with the same session-resolved actor (so a gated
  # item is visible to exactly who can download it) — but NOT `:browser`: its
  # `accepts ["html"]` would 406 an `Accept: image/avif` fetch, and none of its
  # CSP/frame headers mean anything on an image. `:delivery`'s bucket is sized
  # for pages; a page's images get their own (see `KilnCMSWeb.RateLimit`).
  scope "/", KilnCMSWeb do
    pipe_through :media_transform

    get "/media/:id/t/:ops", MediaTransformController, :show
  end

  # Passphrase submission from a lock page (#496). Its own scope purely so it can
  # carry the tight `:unlock` bucket without putting it on every content GET —
  # `:delivery` still applies, so the failure re-render gets the same layout and
  # code injection the lock page itself had.
  scope "/", KilnCMSWeb do
    pipe_through [:browser, :delivery, :content_unlock]

    post "/_unlock", ContentController, :unlock
  end

  # Public content delivery (HTML). Defined last among "/" routes so the
  # root-level `/:slug` page route can't shadow auth/editor/SEO/dev paths above.
  # Only published content is reachable (see ContentController).
  scope "/", KilnCMSWeb do
    pipe_through [:browser, :delivery]

    # The site root: the published Home page when the site has one, else the
    # stock template (`PageController.home/2`).
    get "/", ContentController, :home
    get "/blog", ContentController, :blog_index
    get "/blog/:slug", ContentController, :show_post
    # Public on-site search (#149). Literal path, before the `/:slug` catch-all.
    get "/search", ContentController, :search
    # Generic delivery for any other content type at `/<plural>/<slug>`. Defined
    # after the literal `/blog` routes (so posts win) and alongside the
    # single-segment page route (different arity — no collision).
    get "/:type/:slug", ContentController, :show_content
    get "/:slug", ContentController, :show_page
    # Anything deeper only exists as a (manual) redirect source — e.g. a legacy
    # `/2019/05/old-post` imported from a previous site (#457). 301 or 404.
    get "/*path", ContentController, :fallback
  end

  # Other scopes may use custom stacks.
  # scope "/api", KilnCMSWeb do
  #   pipe_through :api
  # end

  # --- Content-Security-Policy plugs ----------------------------------------
  #
  # Override the static CSP from `put_secure_browser_headers` above with a
  # per-request nonce (strict) or a relaxed dev-only policy (AshAdmin tooling).

  # The transform route only READS the session (to know who is asking about a
  # gated item). Left alone, the session plugs mark it for writing even when
  # nothing changed, and the resulting `Set-Cookie` makes a shared cache refuse
  # to store the image — every CDN in front of Kiln would pass transforms
  # straight through.
  defp read_only_session(conn, _opts), do: configure_session(conn, ignore: true)

  defp put_no_store(conn, _opts) do
    Plug.Conn.register_before_send(
      conn,
      &Plug.Conn.put_resp_header(&1, "cache-control", "private, no-store")
    )
  end

  defp put_browser_csp(conn, _opts) do
    nonce = generate_csp_nonce()

    conn
    |> Plug.Conn.assign(:csp_nonce, nonce)
    |> Plug.Conn.put_resp_header(
      "content-security-policy",
      "script-src 'self' 'nonce-#{nonce}'; #{base_csp()}"
    )
  end

  # Runtime variant of `@base_csp`: identical except `img-src` also allows
  # operator-configured external image hosts (`config :kiln_cms, :csp_img_src`
  # / `CSP_IMG_SRC` — for media libraries whose files serve from an external
  # CDN, e.g. Cloudflare Images) plus Unsplash's thumbnail host while the
  # media library's Unsplash integration is enabled.
  #
  # `media-src` (#494) gets the storage-CDN hosts too, but NOT the Unsplash /
  # oEmbed thumbnail hosts: those serve thumbnails, and widening `media-src`
  # to a host that will never hold a `<video>` source buys nothing.
  defp base_csp do
    # oEmbed card thumbnails (#489). Only the enabled providers' CDNs, and
    # only their *known* hosts — the resolver already refuses a thumbnail
    # URL that is not one of these, so the two lists cannot drift into
    # allowing something nothing renders (or rendering something the policy
    # blocks). Empty when the feature is off, which is the default.
    storage_hosts = Application.get_env(:kiln_cms, :csp_img_src, [])

    # An installed image backend's delivery hosts (#1955) are image-only, so
    # they widen `img-src` and not `media-src`, like the thumbnail hosts.
    img_hosts =
      Enum.uniq(
        storage_hosts ++
          Kiln.ImageBackend.Registry.csp_hosts() ++
          KilnCMS.Unsplash.csp_img_src() ++
          KilnCMS.OEmbed.Provider.thumbnail_hosts()
      )

    @base_csp
    |> widen(@img_src_base, img_hosts)
    |> widen(@media_src_base, Enum.uniq(storage_hosts))
  end

  defp widen(csp, _directive, []), do: csp

  defp widen(csp, directive, hosts),
    do: String.replace(csp, directive, directive <> " " <> Enum.join(hosts, " "))

  # Swagger UI CSP: strict same-origin everything except swagger-ui's cdnjs
  # bundle, plus a per-request nonce for its inline boot script. The same nonce
  # is `:csp_nonce` too (#3267): an error raised in the explorer renders the
  # root layout under this policy, and its theme script carries that assign.
  defp put_swagger_csp(conn, _opts) do
    nonce = generate_csp_nonce()

    conn
    |> Plug.Conn.assign(:swagger_script_nonce, nonce)
    |> Plug.Conn.assign(:csp_nonce, nonce)
    |> Plug.Conn.put_resp_header(
      "content-security-policy",
      "script-src 'self' 'nonce-#{nonce}' https://cdnjs.cloudflare.com; #{@swagger_csp}"
    )
  end

  defp put_dev_browser_csp(conn, _opts) do
    conn
    |> Plug.Conn.assign(:csp_nonce, generate_csp_nonce())
    |> Plug.Conn.put_resp_header(
      "content-security-policy",
      "script-src 'self' 'unsafe-inline' 'unsafe-eval'; #{base_csp()}"
    )
  end

  defp generate_csp_nonce,
    do: 18 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
