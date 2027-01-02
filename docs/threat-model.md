# Threat model: public APIs

The externally reachable surface of KilnCMS, its trust boundaries, the controls
in place, and the residual risks an operator should watch (issue #51). It is a
living document — revisit it whenever a new public route, socket, or outbound
integration is added.

Authorization internals (who-may-do-what per resource) live in
[`policy-matrix.md`](policy-matrix.md) and [`granular-rbac.md`](granular-rbac.md);
data retention and PII handling live in [`data-flows.md`](data-flows.md). This
document is about the network edge.

## Assets

- **Published content** — public by design; integrity (no unauthorized edits)
  and availability matter, confidentiality does not.
- **Draft / in-review content** — must never leak before publish.
- **Audience-restricted content** — published but readable only by users holding
  a matching audience (see the policy matrix). Confidentiality matters, and since
  #337 Phase 2 the audience may be **paid for**, so a leak is also revenue loss.
  Audiences resolve per-organization and fail closed for a foreign org.
- **User accounts & roles** — credentials, password hashes, TOTP secrets,
  passkey credentials, and the `role` / `audiences` attributes driving RBAC.
- **Auth tokens** — AshAuthentication JWTs, magic-link and password-reset
  tokens, preview tokens, collab and bridge socket tokens.
- **API keys** — `kiln_…` bearer keys carrying a `:read`, `:read_write` or
  `:draft_write` scope. A key whose stored scope this release doesn't know (a
  newer release minted it) authenticates as nothing, never as read (#2604).
- **Tenant isolation** — one deployment serves multiple organizations; content,
  media, branding and analytics must not cross org boundaries.
- **Media & object storage** — uploaded files and their storage credentials.
- **Outbound webhook secrets and URLs** — HMAC signing keys for delivery, and
  endpoint URLs, which for a chat tool's incoming webhook are the credential.
  Both are encrypted at rest with `KilnCMS.Keys.Vault`.
- **Payment credentials** — the provider API key and the inbound-webhook signing
  secret, both held through the `KilnCMS.Keys` provider model. The API key has
  full authority over the payment account; the signing secret is what stops
  forged entitlement grants. Off by default — an unconfigured instance exposes no
  payment surface at all.
- **Membership state** — provider customer/subscription ids, pseudonymous but a
  live external reference: acting on them from a clone would affect real billing,
  which is why the staging scrub severs them.
- **Form submissions** — arbitrary end-user input, frequently PII.

## Trust boundaries & entry points

Requests pass through the endpoint plug stack (`lib/kiln_cms_web/endpoint.ex`)
before routing. Three controls live there rather than in the router, and so
apply to *every* surface below: `Plugs.ClientIp` (proxy-aware `remote_ip`),
`Plugs.SetTenant` (host → organization), and `Plugs.ApiCORS` (mounted ahead of
the router so preflights are answered before route matching).

| Surface | Route(s) | Auth | Rate bucket |
|---|---|---|---|
| Public HTML delivery | `/`, `/:slug`, `/:type/:slug`, `/blog`, `/blog/:slug`, `/search`, `/*path` | none | `:delivery` |
| Probes & SEO | `/up`, `/ready`, `/sitemap.xml`, `/news-sitemap.xml`, `/robots.txt`, `/.well-known/security.txt` (+ `/security.txt` redirect), `/llms.txt`, `/manifest.webmanifest`, `/offline.html` | none | `:probe` |
| First-run bootstrap | `/setup` | none — the `:bootstrap_admin` policy (`Checks.NoAdminExists`) + advisory lock in `KilnCMS.Accounts.Bootstrap` are the gate | none |
| GraphQL | `/gql` (GET + POST), `/ws/gql` | optional JWT / API key on `/gql`; optional JWT only on `/ws/gql`, where a bearer that does not verify (an API key included) is refused at connect (#2634) | `:gql` (per operation, on both transports), `:gql_join` (socket connects) |
| JSON:API | `/api/json/**` (GET/POST/PATCH/DELETE) | optional JWT / API key | `:api` |
| API landing | `GET /api` (302 to `/developers`) | none | none (`:browser` pipeline) |
| Headless REST | `/api/content/**`, `/api/resolve`, `/api/locales`, `/api/search`, `/api/site`, `/api/ask`, `/api/provenance/**`, `/api/visual-editing/:type/:slug`, `/api/sync`, `/api/schema`, `/api/menus/**`, `/api/content/:type/:id/revisions/**` | optional JWT / API key | `:api` |
| Change feed (SSE) | `GET /api/feed` | optional JWT / API key; the stream is the anonymous view whatever the credential, like `/api/sync` | `:feed_join` (connects, per address, charged first and refused as a `200` + `event: busy`), then `:api`; open streams capped per API key or address (50) and per node (20,000), resumes replaying at once per node (8) |
| OpenAPI & explorer | `/api/json/open_api`, `/api/json/swaggerui` | none — and **not served in prod** unless `API_DOCS_ENABLED` (#567); the document (never the explorer) also answers any valid API key | `:docs` |
| GraphQL SDL | `GET /api/graphql/schema.graphql` | none where introspection is on; **API key required** in prod unless `GRAPHQL_INTROSPECTION_ENABLED` | `:docs` |
| Headless sign-in | `POST /api/auth/sign_in` | credentials → JWT, or a pending token for a 2FA account | `:auth` + per-account (#478) |
| Headless second factor | `POST /api/auth/sign_in/verify` | encrypted pending token + TOTP or recovery code | `:auth`; the same per-account second-factor budget as the browser prompt (#714, #726) |
| Headless recovery request (#2511) | `POST /api/auth/recovery` (`kind`: `password_reset`, `magic_link` or `sign_in_unlock`) | none; answers `202` for every well-formed request, before any lookup, and redeems nothing (the mailed links are the browser ones) | `:auth`, once (the reset and magic-link actions' own `ClientIpBudget` charge needs a client address in the context, which this path does not set); then each kind's per-address mail budget, applied silently; behind the admin allowlist's sign-in setting |
| Content unlock | `POST /api/content/:type/:slug/unlock`, `POST /_unlock` (CSRF) | passphrase | `:unlock` (`POST /_unlock` also `:delivery`) |
| Media upload | `POST /api/media`, `/api/media/import-url`, `/api/media/uploads[/complete]` | JWT / API key; `:read_write` + editor, checked **before** `POST /api/media`'s body is parsed (the endpoint leaves it unread) | `:api` + `:media_upload` |
| MCP (LLM authoring) | `/mcp` | **API key required** | `:api` |
| Security posture (monitoring) | `GET /api/security/posture` (#2521) | **JWT or API key of an administrator of the request's site required** (never a `:draft_write` key); behind the site's admin allowlist, checked first | `:api` |
| Plugin health (monitoring) | `GET /api/security/plugin-health` (#2571) | **JWT or API key of a platform administrator required** (a site administrator is refused; never a `:draft_write` key); behind the host site's admin allowlist, checked first; answers from the node's cache and never makes an outbound request | `:api` |
| Plugin health check (monitoring) | `POST /api/security/plugin-health/check` (#3136) | **JWT or `read_write` API key of a platform administrator required** (a site administrator, a `read` key and a `:draft_write` key are refused; allowed while the console shares an origin, ADR 0093 `power_neutral/0`); behind the host site's admin allowlist, checked first; starts a forced plugin health check on the node in the background (hex.pm and the notices feed), at most once a minute per node, a floor shared with **Check plugins now**; answers `202` at once (`503` when nothing could be started) and logs the caller's id | `:api` |
| Updater endpoints | `GET /api/updater/request`, `POST /api/updater/request/claim`, `POST /api/updater/reports` ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)) | **the updater's credential required** (`Authorization: Bearer kilnup_…`); a session, a JWT and an API key are refused as no credential at all. A pipeline of its own: no session, no CSRF, no CORS, and **not** behind the admin allowlist (the credential has its own networks) | `:auth` |
| Public forms | `GET /api/forms/:slug`, `POST /forms/:slug`, `POST /api/forms/:slug` | none (no CSRF by design) | `:form`; files sent with a form also have byte budgets, `form_upload_bytes` per address and `form_upload_form_bytes` per form (#2263); the autoresponder also has a per-address budget per site (`KilnCMS.Forms.AutoresponderThrottle`) and hourly ceilings per site and per deployment, its own pool; past them only the autoresponder is withheld |
| Form embed | `GET /forms/:slug/embed` | none | `:delivery` (framing CSP) |
| Form page | `GET /forms/:slug` (#2138): not a route, the last fallback of `/:type/:slug` delivery; active forms of the serving org only | none | `:delivery` (site CSP) |
| Preview | `/preview/:token`, `/preview/:token/live`, `/preview/release/:token` | signed token *is* the credential | `:preview` |
| Headless draft mode | `GET /api/json/*`, `GET /api/content/:type/:slug` and `GET /api/visual-editing/:type/:slug` with `x-kiln-preview-token` / `?preview_token=` (#1887) | signed token, pinned to the serving site, admits its one record on the primary read only; never read on a write | `:api` + `:preview_api` |
| Newsletter | `POST /newsletter/subscribe`, `/newsletter/confirm/:token`, `/newsletter/unsubscribe/:token` | honeypot / opaque token; the confirm and unsubscribe GETs only render a page, the POST changes the subscription (#1664) — confirm's POST is also CSRF-checked | `:form`; the confirmation mail also has a per-address cooldown per site (#2500) and a per-address day across sites, then hourly ceilings per site and per deployment (`KilnCMS.Mail.AnonymousCeiling`), all withholding silently |
| Billing webhook | `POST /billing/webhooks/stripe` | HMAC over raw body | `:billing_webhook` |
| ActivityPub | `GET /.well-known/webfinger`, `/actor`, `/actor/outbox`, `/actor/followers`, `/ap/object/:id`, `/ap/object/:id/:suffix`; `POST /actor/inbox` | none (GET) / HTTP Signature over the raw body (inbox) | `:probe` (GET) / `:api` (inbox) |
| Calendars / feeds | `/calendar.ics`, `/:plural/calendar.ics`, `/:plural/:slug/calendar.ics`, `/:plural/index.json`, `/feed.xml`, `/feed.json`, `/:plural/feed.{xml,json}` (and the category/tag variants) | none (published only) | `:probe` |
| Membership (paid audiences) | `/membership` | optional session | `:delivery` |
| Auth flows | `/sign-in`, `/register`, `/reset`, `/auth/**`, `/auth/passkey/*`, `/auth/site-sso[/callback]` | varies | `:auth`, except `POST /auth/*/password/register`, which takes `:register` **instead** so the two registration doors agree (#724) |
| Second factor | `GET`/`POST /sign-in/verify`; `POST /sign-in/verify/passkey/options` and `/sign-in/verify/passkey` (#2247) | signed `:pending_2fa` token + TOTP or recovery code, or an assertion from one of that account's own passkeys | `:auth`; a submitted code or passkey assertion also per-account, tighter than sign-in (#714), one bucket for both |
| Sign-in unlock (#2250) | `GET`/`POST /sign-in/unlock` (ask for a link), `POST /api/auth/recovery` with `kind: "sign_in_unlock"` (ask headlessly, #2511), `GET`/`POST /auth/unlock/:unlock_token` (the emailed link) | none to ask; the signed, stored `sign_in_unlock` token is the credential, and only the `POST` spends it | `:auth`; the mail also `mail:sign_in_unlock` per address (3/h), charged only for a paused member of the site |
| Credential submits over `/live` | LiveView `"submit"` on the sign-in, register, reset-request and magic-link forms — **all four render on all three auth pages** | credentials → session / account / mail | charged on the *action*, since no plug can reach them: sign-in `:auth` (#715) + per-account (#478); registration `:register` (#724); reset and magic-link `:auth` (#724) + the per-address mail budget |
| Editor / admin LiveViews | `/editor/**`, `/media` | session cookie + role; **Lift sign-in pause** on `/editor/accounts/:id` (#2511) is a standing platform admin's, for a member of the console's site, and so is **Reset two-step sign-in** (#2536), which also asks for the admin's own second factor | none, except the three TOTP actions on `/editor/settings`: per-account, the second factor's own bucket (#727); a code typed for **Reset two-step sign-in** is charged to the admin's own bucket too (#2536) |
| Media bytes | `/media/:id/download`, `/media/:id/stream` | session (a gated item needs its audience) | `:delivery` |
| Image transforms | `/media/:id/t/:ops` | session (same read as the download); unsigned URLs allowlisted, signed ones HMAC-checked | `:media_transform` per request + `:media_render` per cache miss, plus a per-node render gate |
| Media blobs | `/uploads/*` (`Plug.Static`) | none | none (and not covered by the IP block list) |
| Sockets | `/live`, `/ws/collab`, `/ws/bridge` | session / signed token + per-document read / preview token (one document, re-verified until it expires) or API key + per-document read; on `/ws/bridge` a presented credential that does not authenticate refuses the connect rather than reading as anonymous (#2870); only a non-`kiln_` `api_key` under `KILN_API_REJECT_INVALID_BEARER=false` still reads as anonymous | `/live` root joins `:live_join` per address (#1183); `/ws/collab` and `/ws/bridge` connects `:collab_join` and `:bridge_join` per address; every frame on a `/ws/collab` connection `:collab_event` per account (#1305); otherwise none (except the sign-in submit, above) |
| Dev tools | `/dev/dashboard`, `/dev/mailbox`, `/admin`, `/gql/playground` | compile-gated off in prod | — |

**`/ws/collab` is a prototype surface.** Its joins are refused unless
`config :kiln_cms, :collab_prototype` is on, and it is on only in
`config/dev.exs` and `config/test.exs` (`config/prod.exs` pins it `false`,
#1660) — so a production build carries the socket but accepts no CRDT session
(#1324, and [collaborative-editing-spike.md](collaborative-editing-spike.md)). Everything
below about the collab room is modelled as if it were live, because that is the
bar it has to clear before it can be enabled; it is not a live surface today.

**The server-side Ash policies are the authorization boundary.** Every read and
mutation through GraphQL, JSON:API, REST, MCP and LiveView runs through
`Ash.Policy.Authorizer` with the request's actor and tenant. The API layers add
no authorization of their own; they inherit the resource policies. There is no
"the API is trusted" shortcut. `test/kiln_cms/policy_coverage_test.exs` fails the
build if a resource is ever registered without that authorizer.

## Controls in place

- **Authentication** — AshAuthentication: password (bcrypt), magic link (which
  deliberately does not self-provision), API keys, and optional OIDC SSO; plus
  TOTP 2FA and Wax-based passkeys/WebAuthn. Short-lived JWTs with a token store,
  and every stored token revoked on a password change or reset
  (`KilnCMS.Accounts.Changes.RevokeAllTokens`, #734).
- **Authorization** — per-resource `policies`, field policies hiding `role` and
  author PII, a `state == :published` filter as the public-read boundary, the
  orthogonal audience axis, granular per-type and per-field editor grants, and
  block-level `editable_by` field policies (below). The per-type read scope
  (`readable_types`) also covers what hangs off content by type: comment
  threads and tasks are filtered by their stored `content_type`
  (`KilnCMS.CMS.EditorialReadScope`), whatever the document's state, so a
  scoped editor who can read a published page of another type still gets none
  of its editorial discussion. Mention rosters, assignee pickers and comment
  and task mail apply the same rule to recipients, and queued mail asks again
  when it is sent. Backed by the policy test
  suite and [`policy-matrix.md`](policy-matrix.md).
- **API-key scoping** — keys store only a SHA-256 hash, carry an immutable
  `:read` / `:read_write` / `:draft_write` access scope, require an expiry, and
  can be revoked. A `:read` key is refused every write action; a `:draft_write`
  key may only create drafts and edit its own, by an allowlist placed above the
  admin bypass (#2273); no key may hard-delete.
- **Multi-tenancy** — `Plugs.SetTenant` resolves the org from the HTTP host
  (subdomain of `TENANT_BASE_HOST`, then custom domain) and sets it as the Ash
  tenant for the whole request, so tenant scoping applies to GraphQL and
  JSON:API without resolver changes. A host matching neither falls back to the
  default org unless strict host matching is on — `TENANT_STRICT_HOST=true`, or
  unset on a deployment with more than one org (#1547) — which 404s it instead;
  see residual risk 3.
- **Rate limiting** — `Plugs.RateLimit` (per-IP) across nine
  buckets; limits in `lib/kiln_cms_web/rate_limit.ex`. The credential buckets
  (`:auth`, `:register`, `:unlock`) and every `AccountThrottle` budget count in
  Postgres (`KilnCMS.Accounts.ThrottleStore`, #1619), so they hold across nodes
  and restarts; the rest are flood ceilings counted per node in ETS. Inside
  `:delivery`, a request whose `User-Agent` claims to be a search engine, an AI
  crawler, another bot or nothing at all is refused at its own share of the same
  per-address count (#2243, see [Bot budgets](#bot-budgets)); browsers are
  unchanged. **The credential forms
  submit where no plug can reach them:** each is an AshAuthentication
  LiveComponent calling `AshPhoenix.Form.submit/2` in-process, so the
  credentials arrive as a `/live` event and pass no pipeline. (`auth_routes`
  also generates a POST route per strategy action as the non-JS fallback; those
  *are* plug-reachable, which is why the registration one is charged
  `:register` there too — see `KilnCMSWeb.Plugs.AuthRateLimit`.) And all four —
  sign-in, register, reset-request, magic-link — render on all three of
  `/sign-in`, `/register` and `/reset`, hidden from each other only by a CSS
  class, so which page a caller is on bounds nothing.

  They are charged on the *action* instead (#715 for sign-in, #724 for the
  other three) — `KilnCMSWeb.SignInLive` attaches the
  socket's own client address (`:peer_data`/`:x_headers`, resolved through the
  same trusted-proxy rule `Plugs.ClientIp` applies) to the form's context, and
  `Preparations.ThrottleSignIn` charges it on the action. Same bucket as the
  HTTP form, so switching transport buys no second budget; charged only when
  that context is present, so a request that already paid the plug is not
  charged twice. Every one of these charges from a `before_action` hook rather
  than from the `prepare`/`change` body, because those run per changeset build
  and `AshPhoenix.Form.validate/2` builds one **per keystroke** on a
  `phx-change` form — a charge there would lock a user out while they typed.

  **Registration gets its own `:register` bucket** rather than a share of
  `:auth` (#724): it was the unbounded one, at a bcrypt hash and a confirmation
  mail per socket event, but sharing would let a burst of legitimate sign-ups
  lock *sign-in* for everyone behind one office NAT — the shared-NAT trade
  residual risk 5 records. It carries no per-*account* budget, because there is
  no account yet and the address being registered is attacker-chosen: keying on
  it would let anyone deny a specific address its first registration. Password sign-in is limited on a second axis by
  `KilnCMS.Accounts.AccountThrottle` (#478): a flat per-**account** budget,
  which IP rotation cannot escape (twenty attempts per fifteen minutes — see the
  #762 note below on why it is not ten). The IP is charged first and a refusal spends
  no account budget — otherwise a flood from one address could lock out every
  account it named. Deliberately flat rather than escalating —
  a lockout that lengthens each time an attacker burns a window is a denial of
  service against any known address. A successful sign-in, a completed password
  reset and a passkey sign-in each clear it, and so does an emailed unlock link
  (#2250), which clears nothing else ([Account unlock](#account-unlock-2250)). A separate flat per-address budget
  covers the two mail-triggering requests (password reset, magic link) so
  neither becomes a mailbomb; a signed-in applicant's request for a new
  confirmation link has a smaller one of its own (#2607,
  [below](#registration-approval-2251)).

  The **second factor** carries its own, tighter per-account budget (#714): five
  submitted codes per fifteen minutes at `POST /sign-in/verify`, keyed on the
  account the signed pending token names, with a verified code clearing it.
  Tighter because six digits and a skew window are guessable in a way a password
  is not, and because whoever is at that prompt has already got past the first
  factor. It keys on the account rather than on the pending token for the same
  reason: the pending token's five-minute life bounds nothing on its own, since
  re-running the password step mints a fresh one. Since #742 that renewal costs
  a unit of the *sign-in* budget rather than being free — it no longer clears
  on a password that stops at the code prompt — so the two budgets now compose
  rather than one cancelling the other. TOTP codes and recovery codes share the budget; two would be one budget
  twice as large. This refusal is a plain 429 that says so, unlike every other
  refusal in the auth flow: the account is already known to whoever is asking,
  so there is nothing to hide, and a generic "that code isn't valid" would tell
  a legitimate user their correct code was wrong.

  Since #742 the sign-in budget and the second-factor budget **compose**: a
  password that stops at the code prompt no longer clears the first, so an
  account whose second factor is locked out spends first-factor budget on every
  retry — and both controllers tell a refused user to do exactly that. The
  owner can reach this state alone, because #727 shares the second-factor
  bucket with `/editor/settings`: fumble five codes regenerating recovery
  codes, then retry the password, and the first factor can lock too for the tail
  of its own window. A password reset clears both and is the remedy to offer.

  **#762 pulled that lever**: the sign-in budget is now **twenty** per fifteen
  minutes, not ten. Twenty keeps an attacker bound in the same order of
  magnitude — still not unlimited guesses, still one window's tail at worst —
  while putting the self-inflicted compounding case out of practical reach, since
  it now takes twenty password retries inside one window rather than ten. The
  alternatives were rejected as riskier than moving a number: refunding the
  first-factor unit when the second factor refuses reopens the unbounded
  token-minting loop #742 exists to close, and a "hand back one unit" primitive
  would mean `hit/3` is no longer one atomic increment-and-compare, which is
  what stops a simultaneous burst all reading "under budget" and all proceeding.

  A lockout at either sign-in gate **mails the owner** (#728), and it is a much
  stronger signal than the password alert above: reaching that prompt requires
  a pending token, and a pending token is only minted once a **first factor has
  already succeeded**. That case used to be structurally invisible to the
  password alert — sustaining the grind means re-running the first factor,
  which succeeds and forgave the sign-in counter every time, so its budget was
  never reached. Before #728 the one case where a primary credential was
  provably in someone else's hands produced no notification at all. #742 closed
  that reset, so the password alert can now fire on the same attack too; this
  one still rings first, because the second-factor budget is the tighter.

  The copy is careful about two things the obvious wording gets wrong. It does
  **not** say "someone has your password": `AuthController.success/4` is the
  callback for every strategy, so a magic link or an OIDC assertion reaches the
  prompt the same way, and for those users the compromised credential is a
  mailbox or an IdP — the mail names all three rather than sending them to
  secure the wrong account. And it does not assume an attacker, because the
  budget is shared with the settings forms (#727), so an owner who fumbles
  codes there and then signs in trips it with nobody attacking them. Its
  once-per-six-hours budget is separate from the password alert's (and from
  the breached-pause mail's, #3470), so the
  weaker signal cannot suppress the stronger one in exactly the order an attack
  produces them; the refusal is logged when the mail goes and when it is
  suppressed; and a delivery failure hands the window back rather than
  swallowing six hours of alerts with it.
  *Watch:* a lockout confined to `/editor/settings` — no sign-in attempt after
  it — still notifies nobody (#757); different news, because the person there
  holds a session rather than a first factor.
- **CSP & secure headers** — `put_secure_browser_headers` plus a per-request
  nonce-based Content-Security-Policy on browser pipelines, public form
  submissions and the `/newsletter` pages included (#2715); a narrower static
  policy for the token preview endpoint and form embeds (which swap in their
  own embed policy) and a relaxed one scoped to the Swagger explorer. Sobelow checks CSP placeholders in CI.
- **CSRF** — `protect_from_forgery` on browser and LiveView pipelines. Token
  APIs are cookieless (bearer only) and so are not CSRF-exposed. Public form
  submission and RFC 8058 one-click unsubscribe are deliberately CSRF-free;
  see the per-surface notes.
- **CORS** — Corsica, scoped to `/api` and `/gql` only, with an exact-string
  origin allowlist that **defaults to deny** in production and no
  `allow_credentials`. Browser pages stay same-origin.
- **GraphQL abuse limits** — one document pipeline for `/gql` and `/ws/gql`
  (`KilnCMSWeb.GraphqlLimits`). Every document gets complexity analysis with a
  cap of 200, a depth limit of 15 and a token limit of 2,000. These are pinned
  where the pipeline is built, because the socket's Absinthe options are
  replaced after its first document and a plug can override the HTTP ones.
  To-many relationships without a `limit` are priced at five rows each, so a
  relationship cycle (`relatedPosts`, `featuredImage { featuredPosts }`) cannot
  nest for free. What a list or a mutation filters and sorts by is priced too:
  custom field conditions, conditions on built-in columns, the relationships they
  reach through, long `in` lists, long text and extra sort keys
  ([Query cost](headless-graphql-api.md#query-cost)). A subscription's filter and
  sort are held to fixed caps when the client subscribes
  (`GraphqlLimits.SubscriptionFilter`). JSON:API prices the filters on built-in
  fields the same way and refuses a request over 200 with `400`
  `filter_too_complex` (`KilnCMSWeb.Plugs.JsonApiFilterLimit`), and an `/mcp` tool
  call over it, sort keys included, is refused as a tool error
  (`KilnCMSWeb.Mcp.ArgumentLimit`; until 1.20.0 it had no limit). A custom-field value (`fields(names:)`) is priced at the most
  expensive type its selection covers, once per name, without looking the name
  up, so a refusal says nothing about which fields exist. One response key may
  not ask for two different fields, or for one field with two sets of
  arguments (`GraphqlLimits.OneFieldPerKey`): execution merges such fields, so
  their separate prices would not be the price of what runs. A batched `/gql` body may carry 10 operations at most, and each
  is charged to `:gql` (`KilnCMSWeb.Plugs.GraphqlBatchLimit`). Introspection is
  refused in production by a pipeline phase that reads the parsed document, so
  a batched body and a socket document are checked like a single query. Each
  document sent over `/ws/gql` is charged to `:gql` too, under the address the
  socket connected from (`KilnCMSWeb.GraphqlLimits.SocketDocumentBudget`); a
  subscription's pushes are not. Until 2026-09 the cap applied only to single
  `/gql` requests: the socket had no limits, a batch was one request whatever
  it carried, a batched body got past the introspection block, and a socket
  could send any number of documents once connected.
- **MCP batches** — clients of protocol versions before 2025-06-18 may send
  `/mcp` a JSON array of messages. It may carry 10 at most, and each is charged
  to `:api` (`KilnCMSWeb.Plugs.McpBatchLimit`), notifications and malformed
  ones included. From 1.15.1 until 1.20.0 a batch was charged as one request
  whatever it carried. A valid API key was needed, and the policies applied to every call.
- **HTTPS / HSTS** — `force_ssl` with `x_forwarded_proto` rewriting in
  `config/prod.exs`.
- **Post-quantum key exchange on outbound links (#3817, #3818, #3820,
  #3821)** — the release image's builder is Debian trixie (OpenSSL 3.5), so
  the TLS and SSH connections Kiln opens (Postgres, storage, webhooks, mail,
  SSO, SFTP backups) offer hybrid ML-KEM-768 + X25519 first, and the image
  build fails if that goes missing. Their options come from one module,
  `KilnCMS.Crypto.TLS`. Its default profile, `pq_preferred`, adds nothing,
  so a peer without the hybrid still gets classical key exchange;
  `KILN_CRYPTO_PROFILE=pq_required` refuses it on the links to Postgres,
  mail relays, backup destinations and webhooks (#3822)
  ([ADR 0109](decisions/0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md)).
  The posture line `core.post_quantum` reports what a node offers, and
  `mix kiln.crypto.check` what each peer accepts
  ([security-posture.md](security-posture.md#post-quantum-key-exchange)).
  **Residual:** under `pq_preferred`, and on the links `pq_required` leaves
  out, a fallback to classical key exchange is silent, so traffic to a peer
  without the hybrid stays open to record-now, decrypt-later; inbound HTTPS is
  whatever terminates TLS in front of Kiln; and every symmetric key Kiln
  derives is only as strong as `SECRET_KEY_BASE`, which a production boot
  now warns about when it looks weak (#3827).
- **What a push notification says** (#3825) — RFC 8291 fixes P-256, so a
  recorded push could be decrypted by a future quantum computer.
  `KilnCMS.Push.Payload` therefore sends one constant payload under
  `KILN_PUSH_PAYLOAD=minimal`, the default under
  `KILN_CRYPTO_PROFILE=pq_required`: the same bytes for every event and site,
  so its length says nothing either. **Residual:** the VAPID header names the
  sender, and the push service sees the device and the time, from which an
  event can sometimes be guessed; `full`, the default otherwise, names the
  event and the content type; and a node on an earlier release always sends
  that.
- **What workflow and task mail says** — mail crosses relays whose key
  exchange Kiln can't choose, so it can be recorded and decrypted later.
  `KilnCMS.Notifications.MailContents` sends only a link to the inbox (or the
  task list) under `KILN_WORKFLOW_MAIL_CONTENTS=minimal`, the default under
  `KILN_CRYPTO_PROFILE=pq_required`: no title, name, comment, event, content
  type or id, in the subject, either body or the Message-ID. **Residual:** the
  relay sees the sender, the recipient, the time and the link's host, which
  names the site; the digest reads differently from the rest; `full`, the
  default otherwise, holds all of it; automation rules' email is not covered;
  and a node on an earlier release always sends the full mail.
- **Session cookies** — signed *and* encrypted, `SameSite=Lax`, `http_only`, and
  `secure` in production. Wherever `secure` is on, the cookie is also
  **`__Host-`-prefixed** (`__Host-_kiln_cms_key`), which is what makes it
  host-scoped for *writes* as well as reads: orgs are siblings under one
  registrable domain, and RFC 6265 otherwise lets script on any tenant origin
  set a same-named cookie for the parent domain. It would then outrank the
  victim's own — Plug honors the header's *first* cookie of a name, and
  RFC 6265 §5.4 sends longer `Path`s first, so `Domain=.<base_host>;
  Path=/editor` wins on exactly the authoring routes. Browsers refuse to store
  a `__Host-` cookie that is not `Secure`, `Path=/`, and `Domain`-less, so the
  sibling's write is rejected at the source; the prefix rides the same flag as
  `Secure`, and dev, test and e2e keep the bare name over plain HTTP
  (`KilnCMSWeb.SessionCookie`, #686).

  The **remember-me** cookie is inside the same rule (#699), and had to be: it
  is the better credential of the two — a 30-day token rather than a browser
  session — and `sign_in_with_remember_me` runs ahead of `load_from_session`, so
  planting one signs a visitor in who has no session on the target host at all.
  AshAuthentication's default writer hardcodes `secure: Mix.env() != :dev` and
  leaves the name unprefixed, so `KilnCMSWeb.AuthController` overrides both the
  writer and the deleter; both take their attributes from
  `SessionCookie.remember_me_options/1` and the name from
  `remember_me_key/1` — which is also what the *read* path keys on, since the
  strategy's `cookie_name` is set from it. Sign-out deletes it through the same
  override, so the two sides cannot drift into a deletion the browser will not
  match.

  It is read on `:browser_auth` only, never on `:browser`. Signing a visitor in
  writes the session, so `Plug.Session` emits `Set-Cookie` — and `:browser`
  serves public delivery pages marked `public, max-age=60`, where a shared cache
  would be free to store one editor's session cookie against a public URL. A
  remembered visitor who opens an authoring URL is redirected to `/sign-in`,
  signed in there, and sent on.

  *Residual:* signing out revokes only the token in the browser doing it, so a
  cookie copied elsewhere keeps working until it expires — or until something
  revokes every stored token for the account. Two things do: a password change
  or reset, and an administrator's *Sign out everywhere* on the account's page
  under `/editor/accounts`. The password actions do it through an explicit
  `KilnCMS.Accounts.Changes.RevokeAllTokens`, inside the write's transaction —
  the password is not changed if the revocation fails. Not through
  `log_out_everywhere`'s `apply_on_password_change? true`, which
  `KilnCMS.Accounts.User` declared but which never fired before
  AshAuthentication 5.0.0-rc.16: its change was gated on `hashed_password`
  being *touched*, evaluated when the changeset is built, and both actions
  write the hash in a `before_action`. (Once rc.16 made it fire, its
  resource-wide sweep also revoked the session a reset signs its user into, so
  Kiln turned it off.) Until 1.0 that made
  this control a claim rather than a fact, which is how an earlier revision of
  this page came to say it held "since #734" (fixed properly in #734's reopen,
  with the socket half in #1637). The session on the device that changed the
  password is revoked too; the settings page sends the user to sign in again.
  Since #1823 an account holder can also do it themselves: *Active sessions* on
  `/editor/settings` lists their own sessions and signs out one, or every one
  but the current, through `KilnCMS.Accounts.Sessions`. That revokes the
  session's token, the remember-me cookie issued to the same browser (its jti
  is recorded on the session row at sign-in), and closes that session's open
  LiveViews (`SessionEviction.evict_session/2`). Since #2490 it also closes
  that session's `/ws/collab` rooms, whose token names the session, and a
  `/ws/gql` socket opened with that session's own JWT: both subscribe to
  `SessionEviction.session_socket_topic/1` at connect. The browser's own
  **Sign out** closes its session's sockets the same way
  (`SessionEviction.disconnect_sockets/2`); its other tabs follow the revoked
  token on their next request. What is left is listed under
  [Idle timeout and sign out everyone](#idle-timeout-and-sign-out-everyone-2246).
  Since #2246 a site admin can also end sessions on one site: after a
  configurable idle time, or all at once with *Sign out everyone*; since #2491
  a platform admin can end every session on every site at once; see
  [Idle timeout and sign out everyone](#idle-timeout-and-sign-out-everyone-2246).

  **Remember-me and the second factor.** The cookie is a completed sign-in in a
  cookie — the read plug hands it to `store_in_session/2` directly, so it never
  passes `AuthController.success/4` and never reaches the 2FA diversion. Since
  AshAuthentication issues it in `Plug.Dispatcher` *before* `success/4` runs, a
  2FA account would otherwise be handed a 30-day credential having proved only
  its password: tick the box, abandon the code prompt, and the second factor is
  gone entirely. So `success/4` withholds the cookie on the diversion and
  carries the *intent* in the pending token; `TwoFactorController` issues a
  freshly minted one once a code verifies (a fresh mint rather than the withheld
  token, to keep a 30-day credential out of the five-minute pending blob). That
  the resulting cookie then signs the user in later *without* a code is the
  deliberate part — it is a "this device completed every factor" credential, and
  that is what remember-me is for on a 2FA account.
- **Breached-password check (#2240)** — when a password is set (register,
  change, reset, first-run setup) `KilnCMS.Accounts.Changes.CheckBreachedPassword`
  looks it up against the Have I Been Pwned range API by k-anonymity: SHA-1
  here, only the 5-character prefix out (`Add-Padding: true`), the match made
  locally, through `KilnCMS.SafeFetch` with no redirects, a 128 KB cap and a 3 s
  deadline. The site's stance is `CMS.SitePasswordPolicy` (off / warn / block,
  `/editor/password-policy`, admin-only), then `BREACHED_PASSWORD_POLICY`, then
  warn; `block` refuses only an account whose tier is admin (the stricter of its
  global role and its tier on the request's org), and the tier is the
  *target's*, never the actor's. An existing account is also held to the
  strictest policy of every site it administers (#2408). `BREACHED_PASSWORD_CHECK=false` makes no call.
  The lookup runs once per submitted action (a `before_transaction` hook, so
  not per keystroke and holding no connection), after the validations and the
  registration throttle, and nothing identifying the password, hash, prefix,
  account or org is logged or put in telemetry. A site may also have its
  administrators checked as they sign in (#2407, off by default). See
  *Breached passwords* below.
- **SSRF protection on outbound calls** — `KilnCMS.Webhooks.SafeUrl`: HTTPS
  required in prod, private/loopback/link-local/metadata ranges rejected for
  both IPv4 and IPv6, DNS resolved with an all-or-nothing rule and a hard
  timeout. Callers connect to the *pinned* resolved IP with SNI and cert
  validation kept on the original hostname, closing the DNS-rebinding window,
  and follow no redirects — a followed redirect is a fresh resolution the pin
  never sees. `KilnCMS.SafeFetch` packages that plus a streaming byte cap, since
  an attacker-influenced response has an attacker-influenced *length* too.
  Since #753 there is exactly one implementation: every caller that fetches a
  URL the *content* chose — webhook delivery, read-back checks, oEmbed, link checking, federation,
  social posting, portability import, Unsplash import (#1653) — goes through
  `SafeFetch`. A new caller
  reaching for `Req` directly, or copying its `connect_options`, is the bug that
  invariant exists to catch.
- **Upload handling** — uploads validated from bytes rather than declared type,
  EXIF stripped, and blobs served with `Content-Disposition: attachment` and
  `X-Content-Type-Options: nosniff`.
- **Static analysis & dependencies** — Credo, Sobelow, Dialyzer, and two
  dependency audits (`mix deps.audit` against mirego's advisory mirror,
  `mix hex.audit` against Hex's own feed) in CI and `mix precommit`, plus
  `npm audit` on the JavaScript locks in CI. They run every night too, and no
  release image is published while the audit of its locks fails. CodeQL code scanning
  covers the JavaScript/TypeScript (editor, client, embed scripts) and the
  workflows in CI; it can't read Elixir.

## Per-surface risks & mitigations

### Public content delivery
- **Draft leak** — mitigated by the published-state filter on public reads,
  covered by policy tests. *Watch:* any new public read action must carry the
  same filter.
- **Audience leak** — audience-restricted records require reader membership.
  *Resolved (#337 Phase 2):* the delivery payload cache is the anonymous,
  `:public`-only shape, and audience-aware renders (a member's full document, and
  the paywall teaser) bypass it entirely rather than the key gaining an audience
  axis — so a gated payload is never in the cache to be mis-keyed. Those responses
  are `private, no-store` with `Vary: Cookie`, since the public delivery headers
  (`public, max-age=60`) would otherwise let a shared cache serve one member's
  gated render to every anonymous visitor.
- **Scraping / enumeration** — content is public and the sitemap is intentional.
  The `:delivery` bucket caps volume per address, and since #2243 a client that
  declares itself a script or bot, or sends no user agent, is capped lower than a
  browser ([bot-budgets.md](bot-budgets.md)). *Residual:* the class comes from the
  `User-Agent` header, so a scraper that claims to be a browser gets a browser's
  ceiling; this is cost control, not a defence. Front with a CDN to absorb load.

### Image transforms (`/media/:id/t/:ops`)
- **Resource exhaustion** — every distinct parameter set is a decode, a resize
  and an encode, and the route is anonymous. Bounded in layers: unsigned URLs
  may only use an allowlist of sizes, ratios and qualities (a signed URL may use
  any value, and signing needs `KILN_IMAGE_TRANSFORM_KEY` or `SECRET_KEY_BASE`);
  every output side is capped at 4000px and every source at the upload pixel
  cap, the latter checked from the recorded dimensions before decoding; cache
  misses spend a per-IP `:media_render` budget and wait on a per-node
  concurrency gate; and an item keeps at most 200 derivatives, after which
  renders are served but not stored. Parameters and signatures are checked
  before the item is read, so refusals cost no I/O. *Watch:* behind a proxy
  or CDN that isn't configured as trusted, every client shares the proxy's
  address and so one render budget — the same caveat as every per-IP bucket.
- **Signing-key exposure** — a leaked `KILN_IMAGE_TRANSFORM_KEY` lifts the
  allowlist, not the hard caps or the render gate. Rotating it invalidates
  signed URLs already in pages. It must stay server-side; the SDKs say so.
- **Gated media** — the route reads the item with the request's actor through
  the same policy-checked read as `/media/:id/download`, so a gated or
  quarantined item is a 404 there too, and a gated item's derivatives live in
  private storage and are served `private, no-store`.

### GraphQL / JSON:API / REST
- **Authorization bypass** — prevented by Ash policies running with the request
  actor and tenant; there is no unauthenticated mutation path that skips them.
- **Write surface** — `/api/json` accepts POST/PATCH/DELETE including
  publish/unpublish (#330). Gated by resource policies *and* the API-key access
  scope, not by the router. `destroy` is a soft delete; `purge` is never routed.
  Taking content down is held to the same bar as putting it up: `unpublish`,
  `archive` and their scheduled twins sit in the publish policy (#2134), so an
  editor's `:read_write` key on a site where only admins publish gets `403` for
  them, as for `publish`. Before that, an editor who could not publish could
  still unpublish or archive live content
  ([policy matrix](policy-matrix.md)).
- **Mass assignment** — Ash actions accept only declared inputs (`accept`).
- **A stored body that breaks every read** — closed (#2768). A rich text
  body in a malformed Portable Text shape (`marks` as a string, children that
  aren't spans) used to be stored and then fail every render, fire and index
  of the record. A `block_tree` write over JSON:API, GraphQL or MCP, and a
  plugin `:rich_text` field, is now refused with `400` naming the path
  (`block_tree[0].body[0].children[1].marks must be a list of strings (got a
  string)`), and a body stored before that is rendered with the bad nodes
  repaired or skipped.
- **Query cost** — each document is capped at complexity 200, depth 15 and
  2,000 tokens on both transports, and a batch at 10 operations. Complexity is
  a price, not a row count: a relationship list without `limit` is priced at
  five rows and can return more, so the cap limits how deeply lists nest rather
  than how many rows one document returns. Each document on `/ws/gql` is
  charged to `:gql` like a `/gql` request (residual item 11). Introspection is
  off in production.
- **A key used beyond its normal rate** — a verified API key over a rate limit
  on `:api`, `:gql`, `:media_upload`, `:media_transform`, `:plugin_endpoint`,
  `:media_render`, `:preview_api`, `:unlock` or `:feed_join` (not `:docs`)
  raises the platform's `api_key_rate_limited` alert (#2245). The limit runs
  before the key is checked, so "verified" means a key that authenticated on
  the same node recently (an entry lasts 5 minutes and is refreshed at most
  every 2.5, so a key is forgotten 2.5 to 5 minutes after its last use there),
  held in memory as a SHA-256 of the key
  (`KilnCMS.Security.ApiKeyTrip`); nothing on the refusal path reads the
  database or keys on the presented string, so a client sending a fresh forged
  key each time costs nothing and cannot use up the real key's alert. It is a
  signal, not a control: a key spread across nodes or used only on surfaces that
  never check a key may not alert, and a legitimate key behind a NAT that
  someone else floods can.
- **Error verbosity** — keep `:logger` at `:info` in prod (already set).

### MCP (`/mcp`)
- **Unauthenticated tool use** — prevented: the pipeline requires an API key
  (401 without one). The tool allowlist is compile-time and deliberately omits
  publish and destroy, so an LLM client can author and submit for review but
  cannot publish or delete.
- **An edit to a published record going live unreviewed** — closed (#3347).
  `update_page`, `update_post` and `update_entry` write the live row, so
  before 1.13 a write key could change what readers see on a published
  record with no one reviewing it. Over `/mcp` they now refuse a published
  record (`KilnCMS.CMS.Validations.McpDraftOnly`, keyed on the
  `kiln_surface: :mcp` context `KilnCMSWeb.Plugs.McpSurface` sets), and
  `save_page_working_copy`, `save_post_working_copy` and
  `save_entry_working_copy` stage the edit in the record's working copy until
  a person publishes it ([working-copy.md](working-copy.md)). JSON:API,
  GraphQL and in-context editing still edit a live record directly, on
  purpose.
- **Links that skip review** — accepted, bounded (#3191). `create_content_link`
  and `update_content_link` write payload links, which are not part of their
  source's document: a link on a published record shows at once, with no
  version and no review, and one on a draft goes live with it. The bound is
  the payload-link route's: the write is authorized as an edit of the source,
  `kind: reference` is refused (it mirrors a reference field), a link is read
  only when the key may read both ends, and there is no delete tool. On top
  of that, both tools take a key minted with **Live writes** (below).
- **Tools that change the public site at once** — bounded by a key
  capability. `update_tag`, `update_category`, `create_content_link` and
  `update_content_link` are offered only to a `:read_write` key minted with
  `live_writes: true`, an admin's deliberate choice at mint that cannot be
  added later (`KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites`, a `forbid_if`
  above the `OrgAdmin` rule, so a key on an admin account is held to it).
  Any other key is not offered them and gets `Tool not found`; each such call
  emits `[:kiln_cms, :mcp, :live_write_refused]`. JSON:API and GraphQL are
  not covered by the capability: there the role policies decide. Every
  API-key write to a tag, category, tag group or payload link, on any
  surface, records `api_key_live_write` in the security log in the write's
  transaction, naming the key. `create_tag` and `create_category` stay open
  to every write key on an editor or admin account: a new term changes no published
  page. The posture check `core.api_keys` names every key with the
  capability. Residual: a key minted with Live writes for a model can still
  be steered by text the model reads; the server `instructions` and tool
  descriptions tell the model to confirm these calls with its person, which
  is advice, not a control.
- **Publishing on a schedule from `/mcp`** — prevented
  (`KilnCMS.CMS.Validations.McpDraftOnly`). No tool sets, moves or clears
  `scheduled_at`, and `update_*` refuses a record that has one or is pending
  in a content release that is scheduled or publishing, whatever the key's
  role. A person schedules, and takes a record off the schedule before a
  model edits it.
- **Record text read as instructions** — mitigated, not prevented. `/mcp`
  sends server `instructions` and appends a sentence to every read tool's
  description saying that record text is data written by other people, and
  marks tools with MCP annotations (`readOnlyHint`, `destructiveHint`) a
  client can use to ask before a call (`KilnCMSWeb.Mcp.ToolDefinitions`).
  The controls are the draft-only rules and the Live writes capability above.

### Headless sign-in (`POST /api/auth/sign_in`)
- **Credential stuffing / brute force** — mitigated on two axes: the per-IP
  `:auth` bucket, and the per-account budget in `KilnCMS.Accounts.AccountThrottle`
  (#478), which an attacker rotating source addresses cannot escape. Bcrypt cost
  applies to both — including to a *throttled* attempt, which burns the same
  simulated hash, so response time doesn't reveal that an address is currently
  at its budget. Failures return a generic 401 and so does a throttled attempt;
  the budget keys on the *submitted* identifier, so an address with no account
  throttles identically and the refusal is not an enumeration oracle. The
  account owner is mailed once per window when attempts start being refused.
  The operator can also ask for a human-verification check here with
  `CHALLENGE_API_SIGN_IN` (off by default, so the contract is unchanged; the
  default is deprecated and due to turn on with a provider in a later
  release); see [Human verification](#human-verification-2249). Its failures
  feed the failed sign-in count across accounts like the browser's. With the
  check on, this door counts the account axis per address and client range
  (with an account-wide ceiling of `api_account_ceiling`, 10), reads the
  per-network count for IPv6 clients only, and never reads
  installation-wide pressure. The security posture check says **Review**
  while a provider is set and this door is not challenged.
- **Skipping the second factor** — *closed (#726).* This endpoint used to return
  a full JWT for a 2FA-enabled account on the password alone, where the browser
  flow diverts to `/sign-in/verify`. That made TOTP optional in practice rather
  than in policy: there is no point bounding six digits at one prompt while a
  door next to it does not ask. A 2FA account now gets `200` with a pending
  token instead of `201` with a JWT, and finishes at
  `POST /api/auth/sign_in/verify`.
  - **What is withheld is access to the token, not its existence.**
    `Strategy.action/4` mints the JWT and — because `User` sets
    `store_all_tokens?` — stores it, before anything looks at `totp_enabled?`.
    The second factor gates whether the caller ever receives it. Say it that way
    round: "no token is issued" would tell an incident responder that a
    password-alone compromise leaves nothing to revoke, and it leaves something.

    Since #742 the row's **use** is withheld too, on both doors.
    `PendingSignIn.mint_and_hold/4` moves it to the `pending_second_factor` purpose and
    shortens its expiry to the length of the step, and `claim/1` puts it back
    once a code verifies. `AshAuthentication` requires a row under the `user`
    purpose to authenticate a JWT (`require_token_presence_for_authentication?`),
    so between the two steps the token authenticates nothing, wherever it is —
    and an exchange that is never finished leaves an inert row that expires with
    the step rather than a live credential nobody holds for the JWT's full
    lifetime. The rate was already bounded: #742's first half stopped a password
    that stops at the code prompt from clearing the per-account sign-in counter,
    so an attacker gets `@budget` of them per window per account rather than as
    many as their IP pool allows.

    Held, not revoked: `:revoke_jti` writes a thousand-year `revocation` row,
    and the exchange may still complete. The filter cuts the other way too — a
    release only ever moves a row *off* the hold purpose, and that predicate is
    in the UPDATE's own WHERE rather than checked against the row the caller
    read, so a revocation landing mid-release is not overwritten rather than
    merely usually surviving. A password change or reset (`RevokeAllTokens`, #734)
    and account erasure sweep every row a subject owns, held ones included; sign-out revokes
    only the token held in that session, which a browser waiting at the code
    prompt does not have.

    *Residual:* a hold that cannot be written does not fail the sign-in — it
    logs and leaves the pre-#742 behavior, because refusing instead would turn
    a token-store hiccup into "no account with a second factor can sign in".
    The token is still minted; what is closed is that it is usable.
  - The pending blob is **encrypted** (`Phoenix.Token.encrypt/4`), not signed.
    The browser's equivalent can be signed because it lives in the encrypted
    session cookie; this one is handed to the client, and signing it would
    publish the first-factor JWT it carries in a decodable payload —
    reintroducing the bypass in a form that looks fixed. It follows that the
    blob is itself a credential and has to be handled as one; `docs/api.md` says
    so to integrators, because "opaque" reads as "harmless" otherwise.
  - It is **single-use**: a completed redemption is recorded as spent, so a
    captured verify request cannot be replayed — and a *successful* request is
    the one most likely to be sitting in a log, a CI transcript or a crash
    report. The browser flow gets this by deleting the session key. A wrong code
    or a spent budget does *not* burn it, because neither is a failed
    authentication.
    Single use is **exact**, on one node and on a cluster (#743): the record is
    a `KilnCMS.Accounts.Token` row whose primary key is the blob's `jti`, so the
    INSERT *is* the check and two redemptions of one blob race at Postgres. The
    loser is refused rather than issued a token.

    It was a node-local `Cachex` entry, which failed **open** across nodes — a
    replay landing on a node that never saw the redemption was accepted — and,
    less obviously, could hand out two tokens for one blob on a *single* node
    when both requests resolved before either recorded. Nothing rejects a reused
    TOTP code, so the two only had to arrive together.

    `WebAuthn.take_challenge/1` still makes the node-local trade for its own
    state. `AccountThrottle` no longer does: since #1619 its budgets live in
    Postgres (residual risk #10 below, closed).
  - Codes are charged `AccountThrottle.consume_second_factor/1` on the **same
    per-account bucket** the browser prompt charges. Per-surface budgets would
    let an attacker double their guesses by alternating endpoints, and the
    five-minute pending lifetime bounds nothing on its own — re-running the
    password step mints a fresh token. Since #742 each of those costs a unit of
    the sign-in budget, so the renewal is bounded rather than free. The bucket
    is shared by every node (#1619, residual risk #10 below), so the ceiling
    is 5 per window however many nodes serve the endpoint.
    *Residual:* reaching that bucket used to require a browser session and a
    CSRF token. It now takes five `curl` calls from anyone holding the password,
    and because the bucket is shared it locks the owner out of *both* surfaces
    for the window — the denial-of-service #478 chose a flat budget to avoid,
    arriving by another route. The flat window still bounds it to one window's
    tail rather than an escalating lockout.
  - `two_factor_required` discloses that an account has a second factor, but
    only to a caller who has already supplied the correct password — which the
    browser flow discloses just as plainly by redirecting to the prompt. Every
    refusal *before* that point is still the same generic 401, and costs the
    same bcrypt.
- **Passkeys as a side door** — a verified passkey completes sign-in with no
  TOTP diversion (`KilnCMSWeb.PasskeyController`), and that is policy, not an
  oversight: every Kiln passkey is registered *and* asserted with user
  verification required, so the ceremony proves possession + PIN/biometric — the
  bar the TOTP flow enforces. It is also browser-only; there is no headless
  passkey route, so it is not a second door onto this surface.
  Since #2247 a passkey can also answer the browser's code prompt. That is
  not a second, unbudgeted factor: `SecondFactor.check_passkey/3` charges the
  same per-account bucket as a code before verifying, records the same
  failure event and raises the same owner alert at the limit. The challenge
  lists only the pending account's credentials and is parked bound to that
  account under its own session key, so neither a challenge minted for
  another pending sign-in nor one from the anonymous `/auth/passkey/*`
  ceremony completes it; the assertion's owner, user-verification flag and
  counter are each checked; and it mints no token, only releasing the held
  first-factor one. The headless verify endpoint still takes codes only.
- **Token theft** — JWTs are bearer tokens; clients must store them securely and
  use TLS. Tokens are revocable via the token store.

### Editor / admin LiveViews (`/editor/**`, `/media`)
- **Router gates skipped by a url-less join** — a `/live` join whose payload
  carries neither `"url"` nor `"redirect"` matches no route, and Phoenix only
  attaches a `live_session`'s `on_mount` hooks when a route matched. So such a
  join runs none of the tier gates. The credential is the signed
  `data-phx-session` blob scraped from any page the caller was served, which
  outlives both the visit and a later demotion. *Mitigated (#688):*
  `KilnCMSWeb.LiveRouteGuard` is declared by `use KilnCMSWeb, :live_view`, so it
  is attached to the view rather than to the `live_session` and runs anyway; it
  refuses a connected join that matched no route **and whose session names a
  `live_session`** as a 404, which the channel turns into a client reload rather
  than a crash. (The `live_session` half is load-bearing: a sticky
  `live_render` child is a "main" session that legitimately carries no URL, so
  refusing on "root with no route" would put it in a reload loop.) A test walks
  every `live` route in the router and fails if its view does not carry the
  guard, which is what enforces it for plugin panels rather than assuming it.
  *Watch:* third-party LiveViews keep the framework behavior — AshAdmin's are
  compile-gated to `:dev_routes`. AshAuthentication's are now all routed through
  thin Kiln wrappers, so they carry the guard like everything else:
  `/sign-in`, `/register` and `/reset` through `KilnCMSWeb.SignInLive` (#715),
  and `/password-reset/:token`, `/confirm_new_user/:token`, `/magic_link/:token`
  and `/sign-out` through `KilnCMSWeb.AuthLive` (#701). Before that last one
  those four skipped `:assign_current_org` on a url-less join and rendered with
  the **default org's** branding on a tenant host — no authorization was
  reachable that a signed-out visitor could not reach anyway, but the identity
  on the page was another tenant's, the leak #48 exists to prevent.
  `/sign-out` is worth calling out because it is the one that reads as
  controller-only: `sign_out_route/3` emits a `DELETE` to the auth controller
  **and** a `live` route in its own `live_session`, and only the first appears
  at the call site. Its live half had a replayable session like any other.
  `KilnCMSWeb.LiveJoinWithoutUrlTest`'s exemption list is now empty, which is
  what keeps this true as views are added.
- **Session as the credential** — the whole surface is gated by the session
  cookie plus the per-org effective tier, so the cookie's integrity is the
  boundary; see the `__Host-` prefix under Controls (#686).
- **Second-factor codes over the socket** — `/editor/settings` verifies a TOTP
  code for `disable_totp`, `regenerate_totp_recovery_codes` **and**
  `confirm_totp`. A LiveView event passes no router pipeline, so none of them
  got the per-IP `:auth` bucket: a stolen session could push the event in a
  loop and grind 10^6 at socket speed. On a hit `disable_totp` removes the
  second factor outright, and either of the other two hands over a working
  recovery-code set. *Mitigated (#727):* all three charge
  `AccountThrottle.consume_second_factor/1` — five per account per fifteen
  minutes, the **same** bucket `/sign-in/verify` uses, so they cannot be spent
  independently. The charge lives on the Ash action rather than in the
  `handle_event` clauses, so a future caller inherits it.
  *Watch:* the bound holds across nodes since #1619 (residual risk 10), and it
  bounds *guessing* only. It hands a stolen session a small denial-of-service it did not have:
  five wrong codes here deny the real owner `/sign-in/verify` for the rest of
  the window. That is strictly less than what the session already grants, so
  the trade is accepted.
- **A second factor added from a stolen session** — adding a passkey, or
  an authenticator app to an account that has none, needs only a signed-in
  session. Whoever holds a stolen one can add a factor of their own and sign
  in again with it after the owner's session ends, with no failed sign-in for
  the owner to notice. *Mitigated (#2247):* every factor added mails the owner
  after the commit (`KilnCMS.Accounts.SecondFactorNotice`), with the advice
  to reset the password (which revokes every session) and ask a site admin.
  The mail names no passkey, because its name is attacker-chosen text. An
  account holds at most 20 passkeys and registers at most 5 an hour
  (`Validations.PasskeyCap`, `Changes.ThrottlePasskeyRegistration`, per
  account in `ThrottleStore`), so "a mail per factor" cannot become a flood
  of the owner's inbox or the instance's relay quota.
  *Watch:* the mail detects; it does not prevent. A thief who also controls
  the owner's mailbox is not stopped by it.
- **`setup_totp` as a second, code-free door to the same removal** —
  `confirm_totp` was never scoped to an enrollment in progress, so on an already
  -enrolled account it checked the account's **live** secret; a session that
  called `setup_totp` first got a fresh secret written straight into
  `totp_secret` with `totp_confirmed_at` nulled in the same call — turning 2FA
  off with zero code guesses, no budget charged, and nothing telling the owner
  the account had stopped asking (#754). *Mitigated (#754):* `setup_totp` now
  stages the new secret into a separate `totp_pending_secret` attribute and
  touches nothing else; only `confirm_totp` — checked against the *pending*
  secret and still budgeted (#727) — ever promotes it to `totp_secret` and
  stamps `totp_confirmed_at`. Enrolling (or re-enrolling) can therefore never
  by itself disable an existing factor. *Watch:* a session that completes both
  `setup_totp` and `confirm_totp` with a code of its own choosing still
  replaces *which* secret backs the account's 2FA — `totp_confirmed_at` never
  goes false, but the owner's own authenticator silently stops working. That
  swap is not new here (the pre-fix `setup_totp`+`confirm_totp` pair could
  reach the same end state, just via a moment where 2FA visibly dropped) and is
  tracked separately rather than folded into this fix.

### Blocked addresses

An admin (#2242) can refuse an address or range per site from `/editor/ip-blocks`; see
[ip-blocking.md](ip-blocking.md).

- **What it stops.** Every dynamic route, via `KilnCMSWeb.Plugs.IpBlock` straight
  after tenant resolution, and the sockets (`/live`, `/ws/gql`, `/ws/collab`,
  `/ws/bridge`), which check the same list on connect. The answer is an empty
  `403`; nothing says a list exists.
- **What it does not.** `Plug.Static` assets and `/uploads/*` are served above the
  tenant lookup and cannot be scoped to a site, so a block does not cover them
  (see "Media" below): refuse those at a CDN or proxy. Loopback is never blocked,
  and `/up` and `/ready` are exempt.
- **The address is only as good as the proxy config.** The rule matches the
  address `KilnCMSWeb.Plugs.ClientIp` resolves. Behind a proxy with
  `TRUSTED_PROXIES` unset, or without that proxy on it, that is the proxy, so a
  rule would block every visitor.
  The console page warns when it sees that state.
- **It cannot lock the operator out silently or wholesale.** Ranges wider than
  `/8` (IPv4) or `/16` (IPv6) and anything overlapping loopback are refused on
  write; a rule containing the admin's own address needs confirmation.
- **It fails open.** An unreadable list lets requests through rather than taking
  the site down with the database. Nothing is cached from a failed read.
- **Who can edit.** Organization admins only, every action including the read; no
  API surface exposes it, so a leaked API key cannot lock a site out.
- **No address in logs.** The refusal counter `kiln_cms.ip_block.refused.count`
  carries the surface and the matched rule's `source` (`admin` or
  `scanner_guard`, #3499), never the address. The sampled `ip_block_refused`
  security event and the site's `blocked_ip` alert (#2245) carry the matched
  rule, the surface and the source, with no IP address or user agent. The client network is used only as a sampling
  key, held in memory for one window and hashed in the throttle table.
- **An alert, without a flood.** A refusal reaches the database only after
  in-memory gates (one per client network per site per 15-minute window, at most
  20 networks per site per window for each rule source, on each node), so a
  blocked flood costs no write per request. The cost is a bounded stream of
  admin alerts: one alert and at most one summary per site per window, which an
  admin can turn off. A refusal by a temporary rule the scanner guard added is
  logged but raises no alert (#2810), and is gated apart from admins' rules, so
  a scanner flood cannot use up the samples an admin's rule gets. Which rule
  source a rule has (`IpBlockRule.source`) is set from the creating actor,
  never from input: a person cannot mark a rule of their own as automatic to
  silence it. Where both kinds of rule contain an address, the admin's matches.
- **Limits.** Matching is per source address: it does not stop a distributed
  source, and a visitor can change address. Expired rules are not swept.

### Admin allowlist (#2248)

`KilnCMS.Security.AdminAllowlist`, `KilnCMSWeb.Plugs.AdminAllowlist`,
`KilnCMSWeb.AdminAllowlist`. A site admin can restrict the console and every
sign-in route to listed networks at `/editor/admin-allowlist`; see
[admin-allowlist.md](admin-allowlist.md) and
[ADR 0019](decisions/0019-the-admin-allowlist-fails-closed-and-only-the-operator-lifts-it-from-outside.md).

- **What it stops.** A stolen admin (or any) password, session cookie or
  remember-me cookie used from outside the listed networks to reach the
  console, its exports, `/setup` or any sign-in route, including the headless
  password exchange `POST /api/auth/sign_in`, and any credential, API keys
  included, used from outside to read the site's security posture
  (`GET /api/security/posture`, #2521) or the installation's plugin health
  (`GET /api/security/plugin-health`, #2571), or to start a plugin health
  check (`POST /api/security/plugin-health/check`, #3136). The password form checks the
  password over its LiveView socket (`SignInLive`), so the socket join is gated
  as well as the HTTP request; otherwise an outsider could test passwords.
- **Gated by route, not by path.** The HTTP gate is the router pipelines
  `:admin_allowlist` and `:admin_allowlist_api` (the console's surface) and
  `:sign_in_allowlist` and `:sign_in_allowlist_api` (sign-in's, #2493), first
  in each gated
  `pipe_through`, ahead of `fetch_session`: a refused request reads no session
  and is never signed in by a remember-me cookie. The socket gate is an
  `on_mount` hook on every LiveView module and in every gated `live_session`,
  acting for exactly the `live_session`s behind the pipeline.
  `test/kiln_cms_web/admin_allowlist_routes_test.exs` pins the gated route set
  route by route, so a new console or sign-in route cannot land ungated by
  accident.
- **Fails closed.** An unreadable list answers `503` and refuses joins, and is
  not cached. The exception is a site this node last read as off, which stays
  off through a failed read (per node, a day, replaced by any save), so a
  database blip does not take every site's console down. A host that resolves
  no site refuses a gated join. Public delivery never reads the list.
- **Cannot lock the saver out.** A save that does not admit the address the
  page was loaded from (and the socket's own address, when it has one) is
  refused, as is one made while a forwarding header arrives that nothing
  trusts. Loopback, and ranges wider than `/8` or `/16`, cannot be listed.
- **A narrowing list is confirmed before it applies (#2494).** The check above
  sees the address the admin is at now, not one a NAT pool or a VPN picks for
  the next request. So a save that turns the list or its sign-in half on, or
  leaves out a network it had, is stored as pending
  (`Changes.DeferNarrowingAdminAllowlist`), and the gates never read it.
  `POST /editor/admin-allowlist/confirm` applies it
  (`Changes.ConfirmPendingAdminAllowlist`): an ordinary request, with a CSRF
  token, that has passed the active list's gate and must come from an address
  the pending list admits. It carries the `pending_at` the page showed, so a
  list swapped in meanwhile is not confirmed unseen. Since #3941 it also
  carries the address of the page's live connection in a token the server
  signed for that person, site and pending list (a missing or borrowed one is
  refused), and applies only while the active list still matches the hash stored
  with the pending one. After 10 minutes the pending list lapses, decided on
  read, so no job has to run for that; a sweep records the lapse. Any
  admin of the site may confirm or discard. It guards against a mistake, not
  against a hostile admin, who can confirm their own list. The other side of
  it: narrowing the list in an incident takes a second click.
- **Break-glass only widens or clears.** `KilnCMS.Release.admin_allowlist/1`
  runs `operator_override` as the `:operator` system actor and records
  `admin_allowlist_overridden`; adding to a list that is off is refused. An org
  admin is refused that action.
- **A refused collaboration connection is told why, and gets nothing else
  (#3941).** The collab socket's connect succeeds for a signed-in editor the
  list refuses, so that the page can reload instead of editing on. Such a
  socket carries a mark that makes every join answer `network refused` before
  any document is looked up, has no session topic, and closes itself after 10
  seconds. It is reached only with a valid token for a live session, and it
  tells its holder what the HTTP gate's refusal page says to anyone. Where the
  socket cannot see its client, the page's allowlist stamp vouches for it from
  inside that token: same site, five minutes, and never over an address the
  socket does see.
- **A refused live connection is told why, and gets nothing else (#4093).** The
  join of a gated LiveView from outside the list is answered with a redirect to
  `/editor/connection-refused` before the view's `mount` runs, so it is served
  nothing. The page sits behind the same HTTP gate, is static, and names no
  address, entry or person. Its `reason` says only that the list couldn't be read
  or the client couldn't be seen, and is never echoed. A browser holding unsaved
  text stays on its page and connects again; each attempt is judged, counted
  against the join budget and recorded (sampled) like the first. What the
  browser does with the answer decides nothing.
- **The block list wins.** `KilnCMSWeb.Plugs.IpBlock` runs at the endpoint
  before any gated pipeline.
- **No platform-admin exemption.** The gate runs before anyone is known, so
  an exemption would make a stolen platform credential the bypass.
- **Sampled, address-free telemetry.** `admin_access_refused` is sampled per
  site and address (an IPv6 address per `/64`) because anyone outside can
  cause it. The counter `kiln_cms.admin_allowlist.refused.count` carries
  surface and reason, never the address.
- **Residual risks.**
  1. **Stamp-vouched socket joins.** Where the socket cannot see the client
     (`TRUSTED_PROXY_HEADER=forwarded`, or a request on Fly.io or App
     Platform that arrived without the platform's header; since #2494 the
     endpoint otherwise copies that header for sockets, ADR 0115), a join is
     admitted on the address the HTTP gate stamped into the page's signed
     LiveView session. A session
     token carried to another network, or scraped from a page, can join for up
     to **5 minutes** after the HTTP load that stamped it; after that the join
     is refused and the page must reload over HTTP.
  2. **Platform-header spoofing from inside the platform.** `CLIENT_IP_HEADER`
     trusts the platform's header with no peer check. A machine inside the
     platform's private network (another app in the same Fly.io organization,
     a Railway project's private network) can reach the app directly, set the
     header to a listed address and bypass the list.
     Since #2494 that holds for socket joins and `/ws/collab` as well as
     HTTP: the endpoint's `x-kiln-client-ip` copy carries whatever the
     platform header said.
  3. **Long-poll keeps its first connect info.** The LiveView long-poll
     transport evaluates `connect_info` on the first poll; later polls from a
     different address are not re-checked until the session reconnects.
  4. **A session cookie carried outside still reaches the ungated signed-in
     routes**: `/account` (the reader's own settings) and the media routes
     (`/media/:id/download` and its siblings), which serve what the session
     may read. It cannot reach the console.
  5. **Issued JWTs and API keys keep working anywhere**, including a JWT
     obtained from a listed network before the attacker left it, on every
     surface but `GET /api/security/posture` (#2521),
     `GET /api/security/plugin-health` (#2571) and
     `POST /api/security/plugin-health/check` (#3136), which are behind the
     allowlist whatever the credential. An API key can be bound to networks
     of its own when it is created (#2494,
     [below](#api-keys-bound-to-networks-2494)); a JWT cannot.
  6. **The kill switch is not in the security log.** `KILN_ADMIN_ALLOWLIST_DISABLED`
     has no site and no person; the boot log warns and the allowlist page
     shows a banner, and the platform's environment history is the only trail.
     The direct SQL recovery is not recorded either.
  7. **Rolling back turns the control off silently.** A release before #2248
     has no gate; the table stays and is ignored. The upgrade notes say so.
  8. **Members are gated with admins, unless the site opts out.** While a list
     is on and "Also restrict sign-in" is on (the default), members, readers
     and apps that sign people in from their own devices can only sign in from
     listed networks.
  9. **With "Also restrict sign-in" off (#2493), passwords work from
     anywhere.** The sign-in routes and `POST /api/auth/sign_in*` answer every
     network, so an outsider can test a password and, with an admin's, get a
     full-role JWT that JSON:API, GraphQL and MCP accept from anywhere. The
     console, `/setup`, `/ws/collab` and the two monitoring endpoints stay
     gated. The
     setting is the site admin's, audited as `sign_in` on
     `admin_allowlist_changed`; the page recommends two-factor sign-in.

### API keys bound to networks (#2494)

`KilnCMS.Security.ApiKeyNetwork`. A platform admin can list, when creating a
key, up to 100 addresses or ranges it may be used from
([how to](account-administration.md#give-an-app-or-service-an-api-key)). It is
opt-in: a key with no networks works from anywhere.

- **What it stops.** A key that leaked from a repository, a build log or a
  laptop, used from anywhere but the networks of the service it was made for.
- **Checked wherever a key signs in**: `ApiKeyAuth.verify_key/3` (JSON:API,
  GraphQL, `/mcp`, the change feed, the API docs and the rest of `/api`),
  `POST /api/keys/rotate` and the `/ws/bridge` connect. A refused key has not
  authenticated: no actor is set, it is not noted as used, and it cannot
  rotate.
- **Fails closed on an unknown address.** An address that can't be seen is
  refused, over HTTP and on the bridge socket: a listed proxy named no client,
  or no readable one (a client whose own address is inside a listed range
  included); a request with a forwarding header came from an address
  `TRUSTED_PROXIES` doesn't list, or arrived with no list in effect while
  `CLIENT_IP_HEADER` is set but refused; or the platform header is missing while
  `CLIENT_IP_HEADER` is honoured
  ([ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md)).
  With no proxy configured, a proxy's address is not unknown: with
  neither `TRUSTED_PROXIES` nor `CLIENT_IP_HEADER` in effect, or with
  `TRUSTED_PROXIES=none` behind a proxy after all, a key whose
  networks include the proxy is accepted from anywhere. The form that creates
  the key warns about it (#3942).
- **Says nothing.** The refusal is what an unknown key gets, the same status,
  content type and body, so whoever holds a stolen key can't tell that it is still live.
- **Recorded, not alerted.** `api_key_network_refused` goes to the security
  log of the owner's site, with the address and the key's name, once per key
  per 15 minutes. It raises no alert, by decision (ADR 0019, #3942): the key
  was refused, so nothing got in.
- **Reuse counts from anywhere.** A rotated-away key presented to
  `POST /api/keys/rotate` after the 120-second grace period revokes its whole
  chain and alerts the platform admins, also from outside the key's networks
  (#3942). The networks limit where a key works; reuse shows that a second
  party holds the secret, and an unexpected address makes that likelier. The
  cost, accepted: whoever holds a retired secret can end the chain from any
  address, once, and a person mints a new key.
- **Can't be loosened.** No action changes the networks of a key, and a key
  that rotates itself passes them on unchanged.
- **Residual risks.** (1) The address is the one Kiln resolves, so the limit
  is only as good as `TRUSTED_PROXIES` or `CLIENT_IP_HEADER`; a neighbour on
  the platform's private network can choose the header (residual 2 of the
  admin allowlist, above). (2) A
  range shared with others, such as a cloud provider's egress, admits them
  too. (3) A bridge socket is checked when it connects, not again while it
  stays open. (4) A release before #2494 ignores the networks: rolling back
  lets a bound key in from anywhere.

### The updater's credential and endpoints (ADR 0121)

`KilnCMS.Security.UpdaterCredential`, `KilnCMS.Security.UpdaterAuth`,
`KilnCMSWeb.Plugs.UpdaterAuth`, `KilnCMSWeb.UpdaterController`. The program
outside the app that swaps the image reads the open upgrade request, claims
it and reports back over three routes
([reference](api.md#updater-endpoints)). No shipped updater calls them yet,
and no page creates a credential yet, so on a deployed site they answer
`401` to everyone.

- **Asset.** The claim on an upgrade request, and the reports the System
  page will show. Not the upgrade itself: the updater verifies the signed
  release manifest on its own, so the app cannot make it install anything
  the release key did not sign, and neither can someone who steals this
  credential.
- **A credential of its own.** A token that starts with `kilnup_`, 32 random
  bytes, stored only as a SHA-256 hash and shown once. It belongs to no
  account and no site, always expires (at most 365 days), and can be bound
  to up to 100 addresses or ranges. Only a signed-in platform admin can
  create, list or revoke one; an API key cannot, whatever its access.
- **It opens nothing else.** The token is not an API key (it does not start
  with `kiln_`) and not a JWT, so JSON:API, GraphQL, `/mcp` and the rest of
  `/api` refuse it as they refuse any unknown bearer. Its actor,
  `%KilnCMS.Security.Updater{}`, has no id and no role; the only policies
  that name it are `open` and `claim` on a request and `report` on a report
  (`test/kiln_cms/security/updater_test.exs`). It cannot ask for an upgrade,
  cancel one, list requests, read reports, or read or revoke credentials.
- **Nothing else opens them.** The routes sit on a pipeline that loads no
  session and reads no API key or JWT. A platform admin's cookie, token or
  key gets the same `401` as no credential.
- **One refusal.** No token, a malformed one, an unknown, revoked or expired
  one, one presented outside its networks, and a credential of another kind
  all get the same status, headers and body, so whoever holds a stolen token
  cannot tell that it is still live. The lookup is by the token's hash, and
  nothing before it depends on the token's content except the `kilnup_`
  prefix and a length cap.
- **Outside the admin allowlist, on purpose.** The updater runs on the host
  and calls the site's public address, which an allowlist of the admins'
  office networks would refuse. The credential's own networks do that job,
  resolved from the same client address as an API key's
  ([above](#api-keys-bound-to-networks-2494)), and fail closed when no
  address can be seen.
- **No cross-origin access.** `Plugs.ApiCORS` answers nothing for
  `/api/updater/*`: no `access-control-allow-origin`, and a preflight gets
  no grant. A token is a bearer, so CORS is not what protects it, but no
  page has a reason to call these routes.
- **Rate limited before the credential is looked at.** The `:auth` bucket,
  per address, so guessing tokens and polling both spend it. Every answer is
  `cache-control: private, no-store`.
- **Recorded.** Creating and revoking a credential, in the instance security
  log, with the admin who did it. A live credential presented from outside
  its networks, once per credential per 15 minutes on each server
  (`updater_credential_network_refused`). Not a successful use (the updater
  polls; the row keeps the last use to the minute) and not an unknown,
  revoked or expired token, which anyone can send.
- **A restore and a staging clone end them.** `restore.sh` revokes every
  credential and expires every open request in a restored database
  ([what a restore ends](backups.md#what-a-database-restore-ends-and-what-it-does-not));
  the [staging scrub](staging-environments.md) deletes the credentials.
- **Revoking releases the claim.** An admin cannot cancel a claimed request
  (the real updater may be mid-swap), so `revoke` also ends the open request
  that credential claimed, as `expired`, in the revoke's own transaction
  (`upgrade_request_expired`, `reason: credential_revoked`). The button
  works again at once. A claim reads its credential again once it holds the
  request's lock, so a claim racing the revoke either commits first and is
  released by it, or waits and is refused: no revoked credential is left
  holding an open request.
- **Residual risks.** (1) A stolen live token, used from inside its networks
  or with none set, can claim the open request and write false reports. The
  claim blocks the button, and keeps the real updater from claiming, until
  it runs out (two hours) or the credential is revoked, which releases it.
  Each claim and report names the credential in the security log. (2) The address is
  the one Kiln resolves, so a credential's networks are only as good as
  `TRUSTED_PROXIES` or `CLIENT_IP_HEADER`, as for an API key. (3) A release
  before this one has no such table: rolling back leaves the rows unused,
  and the routes gone.

### Scanner 404 blocking (#2253)

An opt-in control on top of the block list above: `KilnCMS.Security.ScannerGuard`
adds a temporary `IpBlockRule` for an address that racks up delivery 404s or
probes bait paths. Off unless `KILN_SCANNER_BLOCKING` is on; see
[ip-blocking.md](ip-blocking.md#block-scanners-automatically).

- **What it is for.** Slowing automated probing (credential-file and CMS-plugin
  scans) and cutting its load. It is not a defence against a determined or
  distributed attacker: matching is per address, an attacker can rotate
  addresses (an IPv6 host is counted per `/64`), and blocks expire.
- **Browser Fetch Metadata sizes an allowance; it exempts nothing.** A request
  carrying `Sec-Fetch-Mode` or `Sec-Fetch-Dest`, or a `Sec-Fetch-Site` other
  than `none` / `same-origin`, is *browser-signed*. The headers are a client
  claim: any client can send them, with any value, and a browser sent by
  another page sends the same ones a person's navigation does. So they never
  decide whether a miss counts. An ordinary miss from a browser-signed request
  whose user agent names no search engine is charged first to the client's
  allowance (`threshold` per `window_ms`, bucket `scanner_404_claim`, shared
  with the unverifiable crawler-claim tally below, so the two never stack),
  then to the miss counter: a client sending only these trips on miss
  `2 × threshold + 1` (121 by default). A bait hit charges the bait counter
  whatever headers it carries, except one whose `Sec-Fetch-Site` is
  `cross-site` or `same-site`, which is charged as an ordinary browser-signed
  miss. A search-engine claim proven false gets no allowance. The
  `ip_auto_blocked` event records `fetch_metadata: true` when the tripping
  request was browser-signed, as a hint, never as proof.
  [ADR 0113](decisions/0113-browser-fetch-metadata-sizes-a-404-allowance-and-never-exempts-a-request-from-the-scanner-guard.md)
  records the choice.
- **Turning it against others (accepted residual).** A page or email elsewhere
  can make its visitors' browsers request missing paths on a site, and get
  those visitors' addresses blocked for `KILN_SCANNER_BLOCKING_BLOCK_MINUTES`
  (60 by default, up to 7 days). Before ADR 0113, browser-signed requests
  were never counted, so this could not happen; it now takes
  `2 × threshold + 1` missing-path requests from one address in one window
  (121 by default). The
  allowance only absorbs accidental volume (stale links, broken images); it
  does not stop a page built for the purpose. What else follows:
  - **Shared public egress.** A carrier-grade NAT or an office or campus
    gateway on a public address is one client. Its users' browser-signed
    misses add up, and a block refuses all of them.
  - **The cap.** A page with enough distinct visitors can fill
    `max_auto_rules` (300 per site); new automatic blocks are then skipped
    until rules expire or are removed, scanners included.
  - **Staff.** A signed-in visitor's own requests are never counted, but a
    block refuses every request from the address, the console included, so
    signed-in staff behind a blocked address are locked out while it lasts.
    They are not exempted from automatic blocks. A successful sign-in from the
    address in the last 24 hours prevents the block at the moment of the
    trip, the block expires by itself, and an admin elsewhere or an operator
    (`KilnCMS.Release.ip_blocks/1`) can remove it.

  Addresses that are private, loopback, link-local, CGNAT or in
  `TRUSTED_PROXIES` are never counted, and neither is a forwarded request with no
  trusted proxy, unless `TRUSTED_PROXIES=none` says there is none. So a site's
  own proxy or a private office network is not blocked as one scanner. The guard
  stays opt-in.
- **Requests with a forwarding header, where nobody said what is in front.** With
  `TRUSTED_PROXIES` unset, a proxy nobody declared and a client that sends
  `X-Forwarded-For` itself look the same, so the guard counts neither: blocking
  the first would block the site. On a server that clients reach directly, a
  scanner is therefore not counted while it sends such a header.
  `TRUSTED_PROXIES=none` states that there is no proxy, and the request then
  counts against the address that connected
  ([ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md)).
  Until `TRUSTED_PROXIES` is set, `/editor/ip-blocks` says that such requests are
  skipped while the guard is on. What remains is the operator's statement being
  wrong. Under `none`, a CDN or load balancer with a public address is one
  client, and the guard can block it. Kiln warns when a forwarding header arrives
  from a loopback or private address, which it never blocks, but nothing tells a
  public proxy from a visitor.
- **Search-engine exemption, checked by DNS.** A `User-Agent` naming a search
  engine (`KilnCMS.BotClass.search_engine/1`) skips the miss threshold only,
  never the bait threshold, and only until crawler verification (#2254, below)
  proves the claim false. A claim not yet checked or skipped keeps the
  exemption, so a real crawler's first misses from a new address never count,
  unless the address's IPv6 `/64` is marked by another address's failed or
  silent lookup (#2838; see "Rotation inside an IPv6 `/64`" under Bot
  budgets below).
  A scanner claiming to be Googlebot is therefore counted once its address
  fails the reverse-DNS check. A claim whose PTR query got no answer (a
  timeout, SERVFAIL) keeps the exemption only while this node's resolver is
  itself failing (#2588, `KilnCMS.CrawlerVerification.resolver_failing?/1`):
  no lookup had its PTR query answered in the last minute (what the forward
  query then did does not matter, #2840), and a *canary* PTR query for a
  fixed address (`8.8.8.8`, whose reverse zone always answers) went
  unanswered too. Otherwise the silence is the address's own reverse zone,
  which its owner chooses, and its misses count. The guard goes by the last
  canary's answer and assumes the resolver works until one has found
  otherwise ([ADR 0054](decisions/0054-in-crawler-verification-a-silence-the-claimant-controls-counts-against-it-and-one-the-vendor-controls-does-not.md) argues whose silence counts, and why a fixed
  canary decides). A claim whose PTR names one of the
  engine's documented crawl hosts (`*.spider.yandex.com`,
  `*.crawl.baidu.com`, `*.crawl.baidu.jp`, `fulltextrobot-*.seznam.cz`; for
  Google, Bing, Apple and Mojeek, any name under the verification domain),
  and whose forward query for that host got no answer with its full
  one-second budget, keeps the exemption: that silence is in the engine's
  zone, not the address owner's (`CrawlerVerification.crawl_host_silence/3`).
  A forward query left unanswered for any other name under the engine's
  domain is read like an unanswered PTR query, because anyone can be
  delegated such a name and leave it lame (#3451). The PTR answer that gave
  the name counts as the resolver answering, so such a claim counts for at
  least a minute after its lookup (#2840). Verification and the rate
  limiter still accept the broad domains. A DuckDuckBot claim has no DNS
  check, and DuckDuckGo's list is evidence, not proof, since it lags the
  vendor (#2852). One from an IPv4 address outside the fresh list keeps the
  exemption until the address is still outside a list fetched at least 24
  hours after the instance first saw it miss
  (`CrawlerVerification.listing_overdue?/3`; the first sighting is a
  `crawler_sightings` row, so it survives deploys and is shared by every
  node). When no list can answer (over IPv6, where it has no range, #3450; over
  IPv4 while it is missing, stale, off or holds no IPv4 range, #3503), the
  client's own misses are the evidence: the first `threshold` DuckDuckBot
  misses a window from an IPv4 address or an IPv6 `/64` go to the client's
  allowance (`scanner_404_claim`, shared with browser-signed misses) and are
  exempt, and each one after that also counts toward the miss threshold. [ADR 0095](decisions/0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md) records the
  rule. With `KILN_CRAWLER_VERIFICATION=false` the nine search-engine
  names in the user agent are enough, as before. Link-preview fetchers
  (`facebookexternalhit`, `Twitterbot`, `LinkedInBot`) and `Slurp` are not
  exempt in either mode: anyone can claim them and there is nothing to check.
- **Bounded blast radius.** One rule per address, always with an expiry (60 minutes
  by default), so a false positive heals itself; an admin can remove one at any
  time. At most 300 automatic rules per site, so spreading a scan over many
  addresses cannot grow the list or the matcher's cache without bound. At the
  cap a new trip is skipped and logged. The cap counts rules by their
  actor-set `source` (`scanner_guard`), not by the "Automatic:" note, so an
  admin's rule that carries those words does not use up the guard's room
  (#3499).
- **Least privilege.** The guard acts as the `:scanner_guard` system actor, which
  can `create` an `IpBlockRule` and read one kind of security event (a recent
  `sign_in` from an address) and nothing else. It cannot list or remove rules.
  See the [policy matrix](policy-matrix.md).
- **Fails open.** A dropped count, a database fault or a failed sign-in lookup
  never blocks the 404 from rendering. The counting runs off the request path.
  A failed sign-in lookup at the moment of a trip leans toward not blocking.
- **A skipped trip is not retried.** A trip is claimed once per block window, so a
  trip skipped for the cap, a recent sign-in or a database error is not retried
  until the window rolls over. The window itself is fixed, not sliding, so a burst
  split across a boundary may not trip.
- **No address or path in logs or metrics.** The counter
  `kiln_cms.scanner_guard.blocked.count` is tagged by reason only. The
  `ip_auto_blocked` security event carries the address (as the event IP, subject
  to the log's retention and erasure) and never the attacker-controlled path.
- **No alert for its own refusals.** The requests a guard rule refuses raise no
  `blocked_ip` alert (#2810); the block itself is the `ip_auto_blocked` event.
  The cost is visibility: admins are not told that an automatically blocked
  address keeps trying. Its refusals are still in the security log (sampled,
  with `source` `scanner_guard`) and on `kiln_cms.ip_block.refused.count`. A
  guard rule created before the upgrade reads as an admin's (`source` defaults
  to `admin`, not backfilled) and alerts until it expires.

### Bot budgets

Each `:delivery` request is put in a class by its `User-Agent` (#2243,
`KilnCMS.BotClass`): browser, search engine, AI crawler, other bot, or no user
agent. Each class is refused at its own percentage of the `:delivery` limit;
see [bot-budgets.md](bot-budgets.md).

- **What it stops.** Volume from clients that say what they are: a runaway
  `curl` loop, a crawler with no user agent, an over-eager SEO tool. Defaults
  are 50% of the browser limit for other bots and 20% for no user agent.
- **What it does not.** Anything that lies about being a browser, an AI
  crawler or a script. The user agent is spoofable, so those classes grant
  nothing: AI crawlers default to 100%, the same as a browser, and raising that
  class by environment raises it for every spoofer too. Search engines default
  to 200% (#2587), but their claims are checked (next point), and the part
  above 100% goes only to verified addresses; with verification off the
  default is 100%.
- **Search-engine claims are checked by published IP ranges and DNS (#2254,
  #2586).** An address inside the claimed engine's fresh published list
  (Google, Bing, Apple, DuckDuckGo) is verified with no DNS query; a
  DuckDuckBot claim from outside DuckDuckGo's is `{:unverified, :not_listed}`
  (#2852), charged like a claim proven false. Otherwise
  `KilnCMS.CrawlerVerification` looks up the address's PTR name, requires it
  under the engine's published domain (label-aligned, so `evilgooglebot.com`
  fails), and requires the name's forward lookup to contain the address. Only a
  claim **proven** false (no PTR, wrong domain, forward mismatch), or a
  DuckDuckBot claim outside its list, is charged as no user agent. Everything not proven either
  way (lookup pending, skipped, DNS error or timeout, DuckDuckBot with no fresh
  list or over IPv6, a non-public address, untrusted forwarding)
  keeps the search-engine class but held to the `:delivery` limit, so a
  search-engine value above 100% (the default 200% included) is spent only on
  verified addresses: a spoofer typing "Googlebot" never gets more than a
  browser. A DNS outage or a
  busy verifier therefore never refuses a real crawler; the cost is that a
  spoofer whose claim cannot be settled gets what a browser gets. The lookup
  runs off the request path, so a request never waits on DNS.
- **Lookups as an amplification surface.** An anonymous client can make the
  node send DNS queries by naming a search engine from a new address. Bounded:
  at most 3 queries per address (1 PTR, forward only for up to 2 of the first
  3 names, only the client's family), a 3-second deadline per lookup,
  single-flight per address, results cached per address (6 h verified, 1 h
  proven false, 5 min DNS error), at most 16 concurrent lookups per node with
  no queue, and new lookups rate limited per network (IPv4 `/24` 30 and `/16`
  120 a minute; IPv6 `/64` 30, `/48` 60, `/32` 120) and per node (600 a
  minute). A lookup turned away because all 16 slots are busy gives back
  every cap it charged in that minute (#2588), so turned-away starts cannot
  spend a network's or the node's budget. Results are kept in two bounded
  caches, each its own Cachex instance evicted oldest-written first, so a
  flood of new addresses cannot evict anything else: confirmed crawler names
  (10,000 addresses) apart from rejections and DNS errors (50,000). An
  attacker can only write the second, so rotating through addresses cannot
  evict a verified crawler (#2588). The resolver-health canary is one PTR
  query for a fixed address, at most once a minute per node, only while
  lookups go unanswered and the 404 guard asks; it runs on a one-slot
  supervisor of its own and charges no cap. No address, hostname, user agent
  or org is in any verification event or log line.
- **Rotation inside an IPv6 `/64` (#2838).** The 404 guard counts IPv6 per
  `/64`, but a claim is checked per address, so a spoofer sending each request
  from a fresh address was always judged pending or skipped, and exempt. Now a
  finished lookup of the request's own address marks its `/64`: `:failed`
  when it proved the claim false, `:silent` when its PTR query got no answer
  while the resolver answered others, or when its PTR query was answered and
  its forward query got no answer for a name that is not a documented crawl
  host (#3451), or for any name if a slow PTR answer left it less than its
  full budget
  (`CrawlerVerification.network_flagged?/2`). In
  a marked `/64` a pending, skipped or unverifiable claim is counted, and so
  is either of those silences during a resolver outage when the mark is
  `:failed`; a
  `:silent` mark is not read while the resolver fails. A verified claim is
  exempt in any `/64`, and a verified lookup clears a `:silent` mark, never a
  `:failed` one. Marks are IPv6 only, keyed by the `/64` alone (never engine,
  user agent or org), kept an hour from their last write in a bounded cache
  of their own (10,000 networks per node), and written only while the guard
  is on. A refused lookup (a cap, the node cap, a busy slot) writes none.
  [ADR 0086](decisions/0086-an-ipv6-64-that-produced-claimant-controlled-negative-evidence-loses-the-404-exemption-for-unproven-claims.md)
  records why.
- **Residual: marks are per node.** The guard's counters are shared through
  Postgres, but each node marks a `/64` only from its own lookups, so a
  spoofer spread across nodes is exempt on each node until that node's first
  lookup for the `/64` finishes: about one lookup deadline (3 seconds) of
  exempt misses per node. A restart of either result cache wipes the node's
  marks.
- **Residual: the first claims from an unmarked `/64` are exempt** until one
  of its lookups finishes. This is what keeps a real crawler's first misses
  from a new address uncounted.
- **Residual: a `/64` whose lookups are all refused is never marked.** A
  lookup turned away by the node cap or a busy slot produces no evidence, so
  it writes no mark, and its claim is skipped and exempt. An attacker holding
  about three IPv4 `/16`s can keep the 16 lookup slots full, and then rotate
  through a `/64` unmarked. Refusals do not mark on purpose: the shared caps
  can be spent from other networks, which would mark a real crawler's `/64`.
- **Residual: the first silent lookup of an outage can still mark.** Until a
  canary has found the resolver failing, it is taken as healthy, so the
  lookup that meets the start of an outage can write a `:silent` mark. It is
  not read while the resolver fails, and the `/64`'s next verified lookup
  clears it. A lookup whose PTR query was answered and whose forward query
  was not marks even after a canary has found the resolver failing, because
  its own PTR answer counts as the resolver answering (#2840, accepted),
  also when the forward query used up the lookup's time (#4013). That
  covers a name that is not a documented crawl host, and any engine's name,
  Google's included, when a slow PTR answer cut the forward query short, as an
  overloaded resolver can. For the next minute every `:silent` mark on the
  node is read, and every claim whose PTR query got no answer counts.
- **Claims that never run a DNS lookup never mark, so they are tallied
  (#3450, #3503).** DuckDuckBot has no DNS check, so a claim its list cannot
  answer (`:unverifiable`: always over IPv6; over IPv4 while the list is
  missing, stale, off or holds no IPv4 range) never marks a `/64`, and a
  spoofer typing "DuckDuckBot" was never counted. Now its misses go to a
  claim tally of their own (`scanner_404_claim`, with the miss counter's key,
  `threshold` and window, so per IPv4 address and per IPv6 `/64`): the first
  `threshold` a window are exempt, and each one after that also charges the
  miss counter. A client sending only such claims trips on miss
  `2 × threshold + 1`; the trip is `miss_threshold`, as for any client. In a
  marked `/64` they count from the first. A real DuckDuckBot over IPv4 is
  tallied too while no list can answer, so a long fetch failure can get a
  busy one blocked until the rule expires.
  [ADR 0095](decisions/0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md).
- **Residual: mixing tallied and counted misses.** A client (an IPv4
  address or an IPv6 `/64`) that sends
  `threshold` DuckDuckBot claims and `threshold` other misses in one window
  trips nothing, so it gets up to `2 × threshold` misses a window, against
  `threshold` for a client that claims nothing. Bait paths count for it as
  for everyone.
- **Residual: a forward error for a documented crawl host keeps the
  exemption in any `/64`.** It writes no mark, and a mark never overrides it
  (#3451). What is left of that:
  - **A lame delegation under a documented crawl-host name**, such as a name
    under `spider.yandex.com`, still buys the exemption to whoever can point
    a PTR record at it. That takes the vendor delegating away a name of
    the form it documents for its crawlers.
  - **Mojeek's crawl hosts are all of `mojeek.com`**, its verification
    domain, so a lame delegation anywhere under it still buys the exemption.
    [#3478](https://github.com/The-Verscienta/kiln_cms/issues/3478) tracks
    fetching Mojeek's IP list. Google, Bing and Apple use their verification
    domains too, but those name only crawlers.
- **Residual: a vendor outage can count a real crawler whose name is not a
  documented crawl host (#3451).** While Yandex's, Baidu's or Seznam's zone
  does not answer and this node's resolver answers others, the crawler's
  misses count, and over IPv6 its lookup marks the `/64`. A vendor that
  renames its crawl hosts puts all of its crawlers in this case until
  `KilnCMS.CrawlerVerification.Engines` is updated. Verification still
  accepts the new names, so this costs only the exemption and only during an
  outage. The block expires, an admin can remove it, and the next verified
  lookup clears the `:silent` mark.
- **Out of scope: rotation across `/64`s.** The guard counts per `/64`, so a
  holder of a `/48` or wider gets a fresh counter, a fresh mark and a fresh
  claim tally in each.
- **Residual: lookup starvation, narrowed.** An attacker who controls a slow or
  silent reverse zone can still hold lookup slots until the deadline, and an
  attacker who rents several networks (five `/16`s or `/32`s at their
  120-a-minute cap) can spend the node's 600 lookups a minute with real
  lookups. New real-crawler addresses then stay unverified for longer. That
  only costs anything when the operator has set the search-engine value above
  100%, because an unverified claim is held to the browser limit, not
  refused. Busy starts no longer spend the budgets, and a verified result is
  no longer evicted by churn (#2588).
- **Residual: the resolver-health check can be wrong both ways.** A real
  crawler whose reverse zone is slow or flaky (Baidu's and Yandex's are the
  likeliest) is counted like a silent one while the resolver answers others,
  so with the 404 guard on its address can be blocked; the block expires, and
  an admin can remove it. In the other direction, a partial recursion outage
  can look healthy: an answer the resolver serves from its own cache (the
  canary's included) marks the resolver working for a minute, while queries
  it must recurse for fail, and real crawlers' misses are counted meanwhile.
  So does any lookup whose PTR query is answered while forward queries fail
  (#2840).
  The 404 guard is off by default.
- **Trust in vendor lists (#2586).** An address in a vendor's published list
  is verified with no other check, so the list is a trust anchor. It is
  fetched over HTTPS through `KilnCMS.SafeFetch` (pinned resolution, public
  addresses only, no redirect, at most 512 KB) from a fixed URL, and refused
  whole if it is not the expected JSON, holds no range or more than 5,000,
  holds a range wider than IPv4 `/20` or IPv6 `/48` or more than 65,536 IPv4
  or 2^80 IPv6 addresses in total, or overlaps any non-global space
  (private, loopback, shared, link-local, multicast, documentation,
  benchmarking, 6to4, Teredo, NAT64, IPv6 outside `2000::/3`), so a
  compromised or reformatted list cannot verify the world or a proxy's
  address. A non-public client address is never looked up in a list. A
  list's age is how long ago a node fetched it, never the `creationTime` it
  states; a list over 24 hours old, or a refused or failed fetch, verifies
  nothing and proves nothing false, so a vendor outage fails toward
  unverified. Lists travel between nodes over Erlang distribution, whose
  peers are already trusted; a receiving node runs every range through the
  same checks and dates the list by its own clock from the age the sender
  measured.
- **Residual: a list verifies whatever the vendor put in it.** Bing's list
  includes `/28`s in Microsoft Azure space, so whoever holds one of those
  addresses gets the verified search-engine ceiling as Bingbot. The cost is
  bounded by that ceiling (600 a minute with the defaults) and the 404 guard's
  miss exemption; bait paths still count.
- **DuckDuckBot list lag (#2852).** A DuckDuckBot claim outside
  DuckDuckGo's fresh list is `{:unverified, :not_listed}`, with no DNS to
  correct it. The rate limiter charges it as no user agent, so a real
  DuckDuckBot on an address DuckDuckGo added since the last successful fetch
  gets 60 requests a minute (the defaults) until a fetch names it. The 404
  guard does not count it until the address is still outside a list fetched
  at least `:listing_grace_ms` (24 hours) after the instance first saw it
  miss, so lag alone no longer blocks a real crawler. For Google, Bing and
  Apple an address outside the list falls back to DNS, so lag costs nothing
  there. [ADR 0055](decisions/0055-a-fresh-published-list-proves-a-duckduckbot-claim-false-on-its-own-and-a-stale-one-decides-nothing.md)
  is the list rule, amended by [ADR 0095](decisions/0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md).
- **Residual: an IPv4 DuckDuckBot spoofer gets about a day per address.** A
  spoofer outside the list keeps the miss exemption until a list fetched a
  full grace after its first miss: 24 hours plus up to one fetch interval,
  about 24 to 30 hours per address, still at the no-user-agent rate and with
  bait paths counted. A fresh address starts a fresh grace, so a holder of
  many IPv4 addresses gets a day on each, up to 256 live sightings per IPv4
  `/16` per engine; past that, a new address in the same `/16` inherits the
  network's earliest sighting (#3504, the cap below).
- **Residual: a database outage leaves new list-only claims exempt.** The
  first sighting is a `crawler_sightings` row. When the database cannot
  answer, a node's cached copy of a sighting still counts its client, and a
  client with no copy is not counted. The node logs "Crawler sighting store
  unavailable" at `:error` at most once a minute, emits
  `[:kiln_cms, :crawler_verification, :sighting_unavailable]`, and asks the
  database about that client again only after 30 seconds. A missing table
  (a node on this release before its migration) reads the same way.
- **Residual: sightings are pseudonymous to whoever holds `SECRET_KEY_BASE`.**
  A row holds an HMAC-SHA256 of the client's address (an IPv4 address, or an
  IPv6 `/64`) under a key derived from `SECRET_KEY_BASE`
  (`KilnCMS.Keys.ClientDigest`, #3501), and the engine, as `throttle_counters`
  holds its keys. The secret is not in the database, so a dump, a backup or a
  staging clone that runs its own secret cannot test or enumerate addresses
  against the table. Someone holding both the table and the secret can, and
  to them a row is personal data about the client for as long as it lives
  (48 hours from the client's last miss, then the hourly prune). No action
  reads it, no API exposes it, and the staging scrub purges it. Rotating the
  secret restarts every sighting's grace once, toward exemption.
- **Residual: the sighting table is capped per network, not per row.** One
  row per distinct client outside the list and engine, kept 48 hours from its
  last miss, but the upsert caps the **live** rows one network — an IPv4
  `/16` or an IPv6 `/48` — can create per engine at `:listing_network_cap`
  (256, #3504): a client in a network already at its cap inherits the
  network's earliest live sighting rather than a fresh grace clock, so a
  holder of an IPv4 `/16` no longer writes 65,536 rows that each restart the
  grace. The cap is best-effort under `READ COMMITTED` — a simultaneous burst
  into one network can admit up to about one extra fresh row per in-flight
  connection before it settles at the cap — and errs open (toward not
  over-counting a network). The network reaches the table only as an HMAC
  (a nullable `network_hash` column), and a row written before #3504 carries
  a `NULL` network, is counted against none, and self-heals within the
  ≤48-hour TTL as it is rewritten. The cost: a genuine, as-yet-unlisted
  crawler address inside a spoofer-filled network is counted on the network's
  clock, not its own. Each node's cached copies are still capped at 100,000
  clients (`:max_listing_entries`); the table is otherwise bounded by the
  prune, which deletes up to a million lapsed rows an hour in batches of
  10,000.
  [ADR 0095](decisions/0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md)
  records the cap (owner decision (b)).
- **Outbound HTTPS to four vendors (#2586).** One node per cluster fetches
  `developers.google.com`, `www.bing.com`, `search.developer.apple.com` and
  `duckduckgo.com` every 6 hours, and a node with no fresh list queues a fetch
  of the stale ones at boot and every 10 minutes; a cluster-wide unique job
  caps that at one per 10 minutes. It is the first scheduled outbound call of
  a default install. Each request is an unauthenticated `GET` of a fixed URL
  with a bare `KilnCMS` user agent; it names no visitor, site or version, and
  the vendor learns only that the fetching node's IP address runs this
  software. `KILN_CRAWLER_RANGES=false` (or `KILN_CRAWLER_VERIFICATION=false`)
  stops every request; `KILN_CRAWLER_RANGES_CRON=false` stops the automatic
  ones. See [data-flows.md](data-flows.md#optional-subprocessors), and
  [ADR 0056](decisions/0056-the-crawler-ip-lists-are-fetched-on-a-schedule-by-default-because-the-fetch-discloses-nothing-about-the-installation.md) for why it is on a schedule by default and
  [ADR 0057](decisions/0057-one-node-fetches-the-crawler-ip-lists-and-the-others-re-check-what-it-sends.md) for why one node fetches.
- **Outbound DNS to the system resolver.** Each node sends PTR, A and AAAA
  queries for visitors' addresses (never for one inside the claimed engine's
  fresh published list, nor for DuckDuckBot) to the nameservers in its `/etc/resolv.conf`
  (`:inet_res`, not `SafeFetch`: no HTTP, and the names queried are the
  `in-addr.arpa` / `ip6.arpa` name of the client's address, then PTR names
  that matched an engine's domain). The resolver, and the authoritative server
  of the address's reverse zone, learn that this server was visited from that
  address; see [data-flows.md](data-flows.md#optional-subprocessors). With
  the 404 guard on, the canary adds at most one PTR query a minute for
  `8.8.8.8`, which names no visitor.
  `KILN_CRAWLER_VERIFICATION=false` turns all of it off. Why it is on by
  default: [ADR 0058](decisions/0058-crawler-verification-sends-a-visitors-address-to-the-dns-resolver-by-default.md).
- **Switching user agents gains nothing.** Every class charges the one
  per-address counter, so an address never gets past the highest single class
  ceiling. The cost of sharing is that a browser-heavy shared address (an office
  NAT) uses up a script's smaller ceiling.
- **A site cannot widen it.** A site admin may lower a class but not raise it
  above the operator's value: refused on write, clamped on read
  ([ADR 0018](decisions/0018-a-site-may-only-lower-a-deployment-ceiling-refused-on-write-clamped-on-read.md)).
  An unreadable site row is answered with the operator's values, never looser.
- **Never classified.** `:probe` routes (`robots.txt`, `llms.txt`, sitemaps,
  feeds, `/up`, `/ready`) and `/live`, so crawlers can always read the files
  that tell them what to do and probes are never throttled by class.
- **No user agent, address or org in the metric.** The counter
  `kiln_cms.delivery.client_class.count` carries only `class` and `result`;
  `class` is the class charged, so a proven spoof is counted as `empty`.

### Public forms
- **CSRF** — deliberately absent: forms are meant to be posted from third-party
  pages. Abuse is bounded by the `:form` bucket and a honeypot field, and a
  tripped honeypot returns success so a bot cannot distinguish rejection.
- **Framing** — the embed route sets its own `frame-ancestors` from the form's
  `embed_origins` (#648), falling back to the deployment-wide `EMBED_ORIGINS`,
  which defaults to same-origin only (#562), so cross-site embedding is opt-in.
  Per form because a deployment-wide allowlist has to be the union of every
  org's embedders, and that union is what every org's forms become framable by.
  A form's list is written by an org admin — the party whose submissions an
  overlay would harvest — and grants nothing across the tenant boundary.
- **Submission contents** — treat as untrusted PII; retention is covered in
  [`data-flows.md`](data-flows.md).
- **Answers in notification mail** (#3826) — mail crosses relays whose key
  exchange Kiln can't choose. A form's `notify_contents` decides whether its
  notification holds the answers or only a link to the entries;
  `KilnCMS.Forms.NotificationContents` resolves it when the mail is sent. The
  default is the link under `KILN_CRYPTO_PROFILE=pq_required` and the answers
  otherwise, and a stored value this release doesn't know means the link. The
  link mail is built without the submission and names the site, not the form.
  The link grants nothing: the page needs a signed-in administrator of the
  site, and entries load only once its socket is connected, so the first HTML
  holds none. **Residual:** under the default profile a new form mails its
  answers; an autoresponder's `[field:…]` tokens (choices, numbers, dates and
  the submitter's address) and the `form.submitted` webhook carry answers
  under either profile; and a node on an earlier release
  ignores the setting
  ([Rolling back past form mail without the answers](releasing.md#rolling-back-past-form-mail-without-the-answers)).
- **What the automatic reply repeats** — a form's autoresponder mails an
  address the visitor typed, which may be somebody else's. Text a visitor typed
  is not repeated in it: `KilnCMS.Forms.Autoresponder.echoable?/2` allows only
  field types whose value the server constrains (the form's own options,
  numbers, booleans, dates and times) and the first email field while its value
  is the recipient and its mailbox is plain (at most 64 letters, digits, dots,
  underscores and hyphens), so a `+tag` or other symbol is never shown. It is
  an allowlist, so an unlisted type has no token. The rule is applied when a
  template is saved and again when the mail is rendered, where the stored value
  is also cast against the field as it is now. The recipient is cast the same
  way, and must be the address the sending limits were charged for
  (`charged_for?/2`): a field retyped or reordered after the submission can't
  turn another answer into a recipient. **Residual:** a visitor still decides
  that an address gets one of the site's own confirmations, within the
  [sending limits](forms.md#how-often-an-autoresponder-is-sent), and picks the
  options, numbers (15 digits, enough for a phone number) and dates in it. A
  domain that accepts mail for any mailbox lets them choose the mailbox's name
  too, which the body can repeat as plain letters, digits, dots, underscores and
  hyphens. The `To` header always holds the address as typed.
- **Smuggling through a hidden field** (#2262) — a field's condition can hide
  it, and the browser's form script disables a hidden field's inputs, but a
  visitor can re-enable them and a script can post anything. So the server
  decides: `KilnCMS.Forms.submit/3` evaluates every condition again, in form
  order, from what was sent, and drops the value of each field its condition
  hides before storage, the spam checks, the mails and the
  `form.submitted` webhook. Hidden fields are never required, so a value
  cannot be forced in that way either. A JSON submitter is told which names
  were dropped (`discarded`); that list holds only names from the form's
  public schema.
- **Condition values are public** — a condition's rule, values included, is
  in the public form's markup (`data-kiln-condition`) and in
  `GET /api/forms/:slug`. It reveals what answer shows a field, so it must
  never hold a secret (an access code, an internal address); a field that
  should only reach some visitors is not protected by a condition.
- **Scripted submissions** — a site admin can make a form ask for a
  human-verification check (#2249). A submission without a pass is held in
  Spam rather than refused, so a script gets nothing acted on; see
  [Human verification](#human-verification-2249).
- **Redirects to other sites** (#2264): a form must not become an open
  redirect. `KilnCMS.Forms.Redirect` checks `Form.redirect_url` on save, and
  again after the entry is stored, against the form's current redirect and
  its site's current list. Nothing the visitor enters can choose the address.
  The request's host and port decide only between a `303` to a path and a
  page that goes to the full address.
  - **Who decides:** each site's admins list up to 16 exact origins for their
    own forms (`CMS.SiteFormRedirects`). There are no wildcards, and an empty
    list means this site only. No operator setting limits the list, so an
    admin, or anyone using an admin's account, can send that site's visitors
    to any HTTPS site that passes the checks. The `:forms` system actor can
    only read the list. A list that can't be read is never treated as empty.
    Kiln decides whether a site is listed only after checking that the
    person saving may change the form, so someone who may not can't use
    the answer to learn the list.
  - **What's refused:** text Kiln can't read in one clear way, and encoded
    slashes everywhere, even in a query. The rules are strict, so that a
    browser has little room to read an address differently, but Punycode
    handling hasn't been compared with real browsers. Full addresses need HTTPS, except on the same machine in development, test and e2e builds. A
    full address on the form's own site must also pass the path checks, so
    `https://own.example//other` is refused.
  - **The Continue page:** it leads to a full address, and its content
    security policy still has `form-action 'self'`. It's a `200` page with a
    checked `Refresh` header, a link and the address. It needs no script.
  - **Embeds and JSON:** embeds never move by themselves. JSON returns only
    the checked text, and a client that follows it must check it first
    ([API guide](api.md#where-to-send-the-visitor-next)).
  - **If a check fails:** the entry stays stored, the visitor gets the normal
    success message, and a warning is logged with the form ID and a reason,
    but no answers or URL. An error outside the redirect check isn't covered.
  - **What remains:** Kiln can't control a listed site or its own redirects.
    Removing a site stops new redirects from the next check, but can't change
    a page already shown. If a `303` leads to a page that then goes to another
    origin, a browser may block that last step because of `form-action`. The
    visitor then stays on the form and might send it again. Going Back can
    also send a form again in some browsers, so **don't rely on redirects
    to prevent duplicate entries**. See
    [what was tested](forms.md#what-the-back-button-does) and
    [ADR 0100](decisions/0100-a-form-leaves-its-site-through-a-200-page-with-refresh-and-only-for-exact-origins-its-admins-list.md).

### Preview
- **Token as credential** — `/preview/:token` verifies a signed token and then
  loads the record with `authorize?: false`, so token possession is full read
  access to that record in whatever state it is in. Tokens are the sharing
  mechanism for unpublished work; treat a leaked preview URL as a content leak.
  The request log line shows the token as `[FILTERED]`
  (`GET /preview/[FILTERED]`), and the missed-path list never records a path
  that carries it (#2449). See residual risk 6. The same credentials are
  kept out of the other places a URL or its params are written down: params
  and socket-connect log lines (`:filter_parameters`, checked at boot), trace
  URL attributes (`KilnCMSWeb.RedactingSpanProcessor`), and Sentry's request
  URL, `Referer` header and crash-report process state (`KilnCMSWeb.UrlRedaction`).
  See [Observability](observability.md#request-log-lines-for-token-links).
- **Headless draft mode (#1887)** — the same token on `/api/json` and the
  fired-artifact read. It does *not* bypass authorization there:
  `KilnCMSWeb.Plugs.PreviewGrant` verifies it, pins it to the serving site and
  puts a grant in the Ash context, and `Checks.PreviewGrant` adds
  `id == grant.id` to the content read policy for the **primary read** only.
  The published-only actions, search and every write are unchanged, and an
  edge to another draft stays hidden (`LinkEndsReadable`). A presented token
  that does not verify is a 404, never a fall back to the anonymous read.
  A write never reads the token. Responses are `private, no-store`; every
  response of an honoring route `Vary`s on the header; the query-string form
  is filtered from the request log, and Sentry events drop the header and mask
  the parameter (`KilnCMSWeb.SentryScrubber`).

### Media (`/uploads/*`)
- **Unauthenticated access** — local blobs are served by `Plug.Static` with no
  auth, no rate limit and no tenant check. Storage keys are unguessable UUIDs,
  which is the only thing standing between an unpublished asset and the world.
  `Content-Disposition: attachment` + `nosniff` prevent the bucket being used to
  serve active content. S3/MinIO deployments serve media entirely outside the
  app. Accepted by design (security audit 2026-09-27, finding 15, #1666): a
  public media URL is a capability URL. Gated documents and A/V live in
  private storage, which has no static mount and is served only through the
  policy-checked download and stream routes. Operator guidance is in
  [media-pipeline.md](media-pipeline.md#public-media-urls-are-capability-urls)
  and [deploy.md](deploy.md#public-media-is-readable-by-anyone-with-its-url).

### Webhooks (outbound)
- **Gated content is delivered** — a content event carries the full block tree
  whether the document is public, audience-gated, or passphrase-locked. That is
  deliberate: an endpoint is operator-configured, HMAC-signed and SSRF-guarded,
  unlike the anonymously-queryable Meilisearch index, which excludes gated
  content outright (#1006). The payload marks both gates (`audience`, `locked`,
  #1014) so a receiver can filter — but the filtering is the receiver's, and a
  webhook endpoint's blast radius is therefore *every* document that fires an
  event, not only the public ones. Treat an endpoint URL as a credential.
- **SSRF** — mitigated by `SafeUrl` with IP pinning (see Controls).
- **Forgery at the receiver** — deliveries are HMAC-SHA256-signed; a receiver
  that verifies `x-kilncms-webhook-signature` knows a delivery is genuinely
  from Kiln, with unmodified content, and sent within the tolerance window it
  enforces (five minutes by default), because the timestamp is inside the MAC.
  Inside the window a receiver dedupes on the signed `delivery_id`. The older
  body-only `x-kilncms-signature`, which proved origin and integrity but not
  freshness, is no longer sent (0.12.0, #1616). See residual risk 15 and
  [webhooks.md](webhooks.md#verifying-the-signature).
- **Secret disclosure** — each endpoint's signing secret is vault-encrypted at
  rest, so a database dump, backup or replica does not hand out the ability to
  sign deliveries. The trade-off is the vault's: rotating `SECRET_KEY_BASE`
  without re-encrypting orphans the secrets, and each endpoint needs a new one
  ([secrets-rotation.md](secrets-rotation.md)).
  In the console (`/editor/webhooks`, admin-only) each secret is masked to its
  last four characters, and the plaintext reaches the browser only when an
  admin clicks **Reveal** or has just added the endpoint (#2140), so a screen
  share or a saved page of the list doesn't carry it.
- **URL disclosure** — an incoming-webhook URL (Slack, Teams, Discord) is
  itself the credential, and Slack checks no signature. The console shows
  every endpoint URL masked to its host and last four characters, the edit
  form is never pre-filled with it, and **Reveal URL** re-reads the endpoint
  as the admin before sending the full URL (#2245). The governance trail and
  its exports, the "Retraction not delivered" notice and log line, and
  validation errors carry no full URL either. At rest the URL is
  vault-encrypted, and each delivery row, a test ping's stored payload
  included, holds only the masked form (#2794). The staging scrub gives every
  endpoint an address that never resolves and a new signing secret. What
  remains:
  - *Backups and dumps taken before the upgrade* hold every URL in full.
    Nothing in Kiln can change them: regenerate the URL at the provider and
    save the new one on the endpoint.
  - *The plaintext column* keeps its value until the boot job clears it, about
    ten minutes after the first new node starts, and a node of the previous
    release writes full URLs, there and in the delivery log, until it stops.
    `KilnCMS.Webhooks.UrlBackfill.revert/0`, for a rollback, writes them back
    in plaintext on purpose.
  - *Whoever holds both the database and `SECRET_KEY_BASE`* can decrypt them,
    as with everything in the vault. Losing that key loses the URLs too:
    deliveries are refused until an admin enters them again.
  - *The masked form* names the receiver's host and, for a path and query of 16
    characters or more, their last four.
  - *The receiver* is told its own full URL in a Kiln-format test ping.

### Read-back checks (#3951)

After an endpoint acknowledges a change, Kiln requests the consumer's page and
records what it showed (`KilnCMS.Readback`,
[guide](webhooks.md#check-that-the-page-really-changed)). This is one more
address the server dials because someone typed it.

- **Who chooses it.** An admin of the site, per endpoint and content type
  (`KilnCMS.CMS.ReadbackTarget`). It is on no API or MCP tool, and with no
  target no request is made. The pipeline's system actor can only read a target.
  A save or a **Switch on** is refused when the stored address, condition or
  switch is not the one the admin was shown, so nobody approves an address
  another admin swapped in. **Switch off** is never refused for that.
- **What content can add.** Only the document's slug, locale and id, into the
  path, percent-encoded; `.` and `..` are refused. The host is literal, and
  user info, a port other than 443, a query string and a fragment are refused
  on save. The address is never taken from a payload or from anything the page
  says.
- **SSRF.** `SafeUrl` checks the host on save, and `SafeFetch` checks it again
  on every request and connects to the address it checked. Private, loopback,
  link-local and metadata addresses are refused, no setting opens a private
  host, and no redirect is followed.
- **What is sent.** An anonymous `GET` with the user agent `KilnCMS-ReadBack`:
  no cookie, credential, signature or query string.
- **What comes back.** At most 256 KB is read, for the `kiln-revision` meta
  tags only. What is stored is the HTTP status, one of a fixed list of reasons
  and, when the page named this document at a revision Kiln could have issued,
  that revision. Never the body, a header, a redirect's target, another
  document's id or an error's text.
- **Bounded.** At most 11 looks per check over about two hours, 30 seconds for
  each whole request, one request per host every two seconds per node, and a
  queue of three workers. The target and the document are read again before
  every look, so removing an address or switching it off stops the requests.
- **Who sees it.** Admins of the site, on the governance page and in its JSON
  export. No person can write or delete a result.
- **A page can claim what it likes.** The marker is the consumer's own
  statement. A site that puts the current revision on an old page is recorded
  as verified. The check catches stale caches, failed builds and forgotten
  pages, not a consumer that lies.
- **Residual.** A site admin can have the server request any public `https`
  page on the default port and learn its status. Anyone with a browser can do
  the same, except where the other site trusts Kiln's outbound address.
  Don't let a firewall allow list stand in for a sign-in there.

### oEmbed resolution (`OEMBED_ENABLED`, #489)
- **Content choosing the destination** — prevented by design. Kiln does **not**
  use oEmbed discovery, which would mean fetching the embedded page and
  following a `<link rel="…oembed">` — i.e. letting a field any editor can type
  decide which host the server dials, with its egress IP. Endpoints are
  constants in `KilnCMS.OEmbed.Provider`; the URL only selects which of them is
  asked, and a URL no provider claims produces no request at all.
- **The dial itself** — `KilnCMS.SafeFetch` (pinned, no redirects, 64KB cap).
  Belt and braces given the endpoints are constants, but a provider's *DNS* is
  not, and "the endpoint is hardcoded" is the assumption that makes a later
  `OEMBED_PROVIDERS` change quietly dangerous.
- **Provider HTML** — discarded, not sanitized. An oEmbed response carries an
  `html` field of provider-authored iframe/script markup; rendering it means
  trusting a third party with script execution on the delivery origin. Cards are
  built from escaped scalars, and the canonical-iframe rewrite for YouTube and
  Vimeo remains the only thing that emits an `<iframe>`.
- **Thumbnails** — checked against that provider's own CDN hosts, on resolve
  *and* on any write, because the metadata fields are ordinary block scalars an
  editor or a headless caller can set directly. `img-src` widens to exactly that
  list, and only while the feature is enabled.
- **Cost amplification** — a save containing an unresolved embed costs one
  outbound request. Bounded by the resolve being enqueued only when a provider
  claims the URL *and* the block has no title yet, so a resolved document does
  not re-fetch; and by Oban's per-document uniqueness window.

### Ask your content (`GET /api/ask`)
Public and anonymous; generation is off unless an operator or a site admin
configures a generator. Cost and draft scoping are covered under *Other
outbound calls* and in [rag.md](rag.md); this is about what the response
carries.

- **The answer is model output.** It is written by a model that has read
  published content and an anonymous visitor's question, so its text is
  whatever those two steer it to, and the prompt's rules (plain prose, no
  links) are a request, not a control. `KilnCMS.Ask.Answer` is the one path
  from any generator to the `answer` field and holds the result to plain text:
  tags stripped and entities decoded until nothing changes, Markdown links and
  images collapsed to their label, reference definitions broken, every `<`
  that is not followed by a space given one, and link-like text (URLs, `www.`,
  bare domains with a known top-level domain, e-mail addresses, `@host`, IPv4
  with a path or port) cut out unless a retrieved source's title or excerpt
  contains the same text. A final check runs those rules over the finished
  string and drops the answer (`generation: "failed"`) when it still fails.
  The [rules and their limits](rag.md#the-answer-is-plain-text) are in the
  public docs. Covered by `test/kiln_cms/ask/answer_test.exs`.
- **Residual: a link that a source contains.** A URL or domain written in
  published content can appear in an answer, because it is grounded. Whoever
  can publish can already put that link on the site; `javascript:`,
  `vbscript:`, `data:` and `file:` are removed even then.
- **Residual: the client renders it.** The answer is plain text, not escaped
  HTML. A front end that feeds `answer` or the echoed `question` to a Markdown
  or HTML renderer renders the visitor's own text, and characters the rules
  leave alone, such as the fullwidth `＜`, are passed through as they are.
  Rendering both as text is the documented contract.

### A site's own AI provider (`/editor/site-ai`, #1557)
A site admin — a tenant, on a hosted deployment — can point the site's SEO
suggestions, block assist and `/api/ask` answers at their own provider account.
That makes the site admin the one choosing where this server sends content and
a credential, so the operator's trust assumptions do not carry over:

- **The destination** — a closed list of hosted providers, each dialled at the
  provider's own published API root, or one `https://` OpenAI-compatible URL.
  That URL is SSRF-checked at save (`Validations.AiBaseUrl`) and dialled only
  through `KilnCMS.SafeFetch` (re-checked and pinned per request, no redirects,
  1MB response cap), never through `req_llm`'s own client. `ollama` and `vllm`
  are not offered: their default endpoint is `localhost`, the operator's box.
- **Exfiltrating the operator's secrets** — the key is database-only, with no
  env-var or file source, so it cannot be pointed at `SECRET_KEY_BASE` or the
  operator's `ANTHROPIC_API_KEY`. And because `req_llm` fills an unset key or
  endpoint from the operator's `config :req_llm` and `<PROVIDER>_API_KEY`, a
  site request always passes both explicitly (an absent key is sent as `""`,
  which `req_llm` refuses rather than fills). `SiteProviderIsolationTest`
  plants the operator's key and endpoint in every place `req_llm` reads.
- **Exfiltrating the site's own key** — write-only in the form, and dropped
  when the provider or endpoint changes, so a co-admin who was never shown the
  key cannot redirect it to a host they control. Vault-encrypted at rest;
  a `SECRET_KEY_BASE` rotation makes it unreadable
  ([secrets-rotation.md](secrets-rotation.md)).
- **Falling back** — a site whose provider is set but unusable (unreadable
  row, undecryptable key) is refused, never served by the operator's provider.
  Falling back would send its content through an account and DPA it opted out
  of, billed to the operator. See `KilnCMS.LLM.SiteProvider`.
- **Cost** — the `KilnCMS.LLM.Budget` buckets apply to a site's key as to the
  operator's, so `/api/ask` stays rate-limited per caller and per site; each
  call still occupies a process here for up to the feature's timeout.
- **What the provider sees** — the same as the operator's provider would: a
  page's text, a block and the editor's instruction, or published passages and
  an anonymous visitor's question. It is the site's choice and the page says so.

### Breached passwords

`KilnCMS.Accounts.BreachedPassword`, #2240. The one place a derivative of a
password leaves the server.

- **What leaves.** The first five hex characters of the password's SHA-1, as the
  path of `GET /range/<prefix>`, with `Add-Padding: true` so the response length
  does not reveal how many real hits the prefix has (padding lines carry count
  `0` and are never read as hits). The suffix, the password and the account
  stay on the node. The provider learns that *someone* on this IP set a
  password whose hash starts with that prefix, and nothing more.
- **Where it applies.** Self-registration, change password, password reset by
  token, the first-run wizard and accepting a site invitation with a password
  (#2135; judged by the *invited* site's policy for the *invited* tier, not the
  host the link was opened on). An account that exists already (a change, a
  reset, an existing account accepting an invitation) is held to the
  **strictest** policy of the request's site (for its tier there) and of every
  site it administers (#2408, `PasswordPolicy.resolve_for/3`): an active admin
  membership, live temporary grants included, or every site for a platform
  admin, with the operator default standing in for an administered site that
  has saved no policy.
- **At sign-in, where a site asks (#2407).** A site's
  `SitePasswordPolicy.check_on_sign_in` (off by default) has its
  administrators' passwords looked up as they sign in with them, by
  `KilnCMS.Accounts.Preparations.CheckBreachedPasswordAtSignIn` on
  `:sign_in_with_password`, on every host and door (the sign-in form, the form
  `POST`, `POST /api/auth/sign_in`). Editors and viewers never are. The outcome
  is the strictest policy among the administered sites that have the switch
  on (`PasswordPolicy.sign_in/1`); the request's site plays no part. Block
  refuses with `PasswordResetRequired`, revokes the minted token and mails a
  reset link; Warn signs in with a warning. The hook is an `after_action`
  after the password verified and before the remember-me token is minted, so
  one lookup per sign-in, none for a wrong password, a throttled or challenged
  attempt or a keystroke, and before the second factor. Its deadline is
  `sign_in_deadline` (1.5 s). The same prefix is sent at every checked
  sign-in; nothing is cached. See
  [ADR 0085](decisions/0085-an-administrators-password-answers-to-the-strictest-policy-of-every-site-they-administer-and-is-checked-at-sign-in-only-where-a-site-asks.md).
- **Exempt paths, deliberately.** The admin-sent reset *mail* is checked when
  its token is used (it is `reset_password_with_token`), but these set or
  create a credential without a lookup: `AdminPasswordReset` (the admin
  triggers a mail, not a password), magic links, SSO and passkey registration
  (no password is set), `AnonymizeUser` (account erasure), seeds,
  `Beta.Round` and `Staging.Scrub` (operator-run scripts).
- **Fails open.** A timeout, a non-200, a transport or malformed answer, an
  unreadable policy row, or an exception while deciding accepts the
  password, logs one warning without detail, and emits the telemetry event
  with `result: :error`. A membership that cannot be read is not one of
  these: the account's tier is then unknown, and its password is judged as an
  administrator's. This is the right trade for an advisory control: the
  alternative is an attacker, or an outage at a third party, deciding whether
  anyone can change a password. An attacker who can block egress from the
  server (or poison its DNS, which `SafeUrl` pins against) can therefore turn
  the check off; they already hold the network position to do worse.
- **Residual risks.** (1) Fail-open, above, at sign-in too: an attacker who
  can block egress lets a breached administrator password sign in. (2)
  *Closed by #2408:* an admin of org A with `block` is now refused on org B's
  host too. Its cost is that a site's **Off** stops the lookup only for
  people who administer no site that checks; `BREACHED_PASSWORD_CHECK=false`
  is the only guarantee of no request. A failure to read the other sites'
  rows answers `warn` for their part, so an admin of a blocking site can set a
  breached password while that read fails. (3) *Replaced by #2407:* sign-in is
  checked only for administrators, and only of sites that turn it on; a
  breached password held by an editor, or by an admin of sites that do not,
  is still not noticed until it is next set. (4) The warning after register,
  reset or a warned sign-in is a best-effort note held in a node-local cache
  for ten minutes; on a multi-node deployment without sticky routing, or
  after a restart, the person may never see it. The password was accepted
  either way. (5) `warn` is advisory; only an administrator's password can be
  refused. (6) The check is only as complete as the public corpus.
- **The sign-in check, as a signal.** (7) A `403 password_reset_required`, or
  the browser's redirect to `/reset` with its flash, is only reached with the
  correct password, so it tells a credential stuffer that the pair is valid
  *and* that the account administers a site that checks at sign-in. It
  issues no token, which a success would have, so it gives less than the
  sign-in it refuses. (8) Someone holding the breached password can trigger
  the reset mail at will. It is charged to the address's reset-mail budget
  (`AccountThrottle.allow_mail?(:password_reset, email)`, five an hour, shared
  with the owner's own requests and never waived), so they can spend the
  owner's reset mails for the hour, through these sign-ins or the anonymous
  `/reset` form, after which a blocked sign-in mails the owner nothing. So a
  block does *not* always mail the owner. A blocked attempt is not forgiven
  by the per-account sign-in throttle, so repeated ones pause the account (a
  wrong password could already do that), and the pause mail is the notice
  the reset-mail budget cannot silence (#3437): when the counter holds
  blocked sign-ins, `KilnCMS.Accounts.SignInAlert` sends "Sign-in paused on
  your (site) account: choose a new password", saying the attempts, or some
  of them, used the current password and that it appears in a known breach,
  with a bare `/reset` link and no unlock link, IP or count. It is never
  withheld for its cause, so making a window all blocks does not hide the
  guessing mail; it changes the wording. It has a six-hour alert window of
  its own (`AccountThrottle.breach_alert_allowed?/1`, #3470), separate from
  the "Unusual sign-in activity" mail's, for the reason the second-factor
  alert has one: when they shared a window, wrong guesses spent it first and
  the breached pause that followed mailed nothing until it rolled. So an
  address gets at most one of each per six hours, and the breached one can
  only be spent by someone holding the correct password of an administrator
  whose site blocks it. Each window is handed back when its mail fails to be
  queued. What stays open: someone who spends the reset-mail budget and then
  makes too few blocked attempts to fill the sign-in counter (20 per 15
  minutes) never pauses the account, so neither mail goes out and
  the owner hears nothing of those sign-ins. The block
  tally (`AccountThrottle.note_sign_in_block/1`) and the sign-in counter are
  separate rows on the same window, so timing can move the mail between its
  breached wordings, or to the usual one, never to silence. (9) *Closed by
  #3435:* the Warn signal reaches an API client of a two-factor
  administrator on `/api/auth/sign_in/verify`'s `201`, never the `200`
  pending step. The lookup stays at the first factor; its verdict rides in the
  encrypted, single-use pending blob (`KilnCMS.Accounts.PendingSignIn`),
  which the caller can neither read nor forge, written on every blob as `1`
  or `0` so that AES-GCM's visible length does not tell a reader of client
  logs which administrators are warned. A policy that changes between the two
  steps is not re-read: the token is issued with the first step's warning.
  (10) *Closed by #3436:* the reset mail is
  branded for a site whose policy refused the sign-in (the request's site
  when it is one, else the one with the smallest id), so it names a site the
  recipient administers; for a platform admin, who administers every site,
  the request's site. (11) The provider sees the same prefix from the
  server's IP at each checked sign-in of one administrator (nothing is
  cached), so it can see one prefix recurring at sign-in times. The prefix is
  still one of about a million, as at any lookup.
- **Audit.** A refusal at sign-in is `sign_in_failed`, reason
  `breached_password`, unsampled, in the log of each site whose policy
  refused it, and not charged to the failed-sign-ins alert
  ([security events](security-events.md)). When those sites cannot be read
  (only a platform admin's are read at refusal time, and that read can fail), the refusal stands
  and the event is written once in the request's site instead (#3438),
  naming no other site, the account unlabelled unless it is a member there.
  With no request site nothing is recorded.
- **Telemetry.** `[:kiln_cms, :password, :breach_check]`; see
  [observability.md](observability.md#breached-password-checks).
- **Why on by default, and why fail open.**
  [ADR 0031](decisions/0031-the-breached-password-check-calls-a-third-party-by-default-and-fails-open.md).

### Human verification (#2249)

`KilnCMS.Challenge`, `KilnCMS.Challenge.Gate`, `KilnCMS.Challenge.Registry`,
`KilnCMS.Challenge.Siteverify`, `KilnCMS.Challenge.Providers.Turnstile`,
`KilnCMS.Challenge.Providers.Recaptcha`, `KilnCMSWeb.Plugs.ChallengeCsp`; the
contract `Kiln.Challenge.Provider` in `kiln_plugin`. An adaptive check on
password sign-in and registration, configured by the operator for the whole
deployment with one provider: Cloudflare Turnstile (recommended), Google
reCAPTCHA v2, or a plugin's. Off until a provider, a site key and a secret
are set. A site admin can also make each public form ask, and give the site's
forms a provider and keys of its own (both below). Guide:
[human-verification.md](human-verification.md); decisions:
[ADR 0020](decisions/0020-human-verification-is-deployment-wide-and-fails-open-only-within-the-sign-in-budget.md),
[ADR 0021](decisions/0021-a-form-opts-in-to-human-verification-and-an-unverified-submission-is-held-not-refused.md)
for forms,
[ADR 0022](decisions/0022-a-challenge-provider-is-a-plugin-contract-and-the-core-enforces-its-claims.md)
for providers.

- **What it slows.** Password guessing that stays under the per-account budget
  by spreading across accounts, and scripted self-registration. Sign-in asks
  once the submitted address has had `account_threshold` (3) attempts in the
  account window, or the client range (an IPv4 address, an IPv6 `/64`,
  `Cidr.client_range/1`) `ip_threshold` (5) unrefunded attempts in
  `ip_window` (15 minutes); a correct password refunds the unit its own
  attempt reserved, in the current window, and nothing once the range has
  failed `ip_threshold` times, so in effect only failures count there. An
  attempt on the exempt API door reserves nothing and so refunds nothing.
  On the API door (`api_sign_in` on) the account axis is counted per
  address **and** client range (`AccountThrottle.spend_free_api_attempt/3`,
  key `challenge:free_signin_api`), so failures from one range don't make an
  app signing people in from another draw a widget; the account-wide count
  still applies there with a ceiling of `api_account_ceiling` (10, clamped
  below the account budget), so rotating ranges cannot spend the budget, and
  pause the account, without meeting a check. Crowd pressure from
  `KilnCMS.Accounts.SignInVelocity` (below) also asks: a client network on
  the browser sign-in, and on the API door for IPv6 clients only; the
  installation on the browser sign-in only. A known-device cookie
  (`KilnCMS.Accounts.KnownDevice`, below) lifts crowd pressure, and only
  that, for the address it was issued for. Registration asks after
  `registration_threshold` (2) attempts per address per hour, or always.
- **Where it is enforced.** On the actions (`ThrottleSignIn` on
  `:sign_in_with_password`, `RequireRegistrationChallenge` on
  `:register_with_password`), so the LiveView, the no-JavaScript POST and
  `POST /api/auth/sign_in` pass one check. The API is checked only with
  `CHALLENGE_API_SIGN_IN` on. Passkeys, magic links, reset, the second factor,
  single sign-on and invitations are never challenged: each needs a proof the
  guesser lacks, and they are the way in for someone who cannot solve a check.
- **Deployment-wide.** No site setting can turn sign-in challenges off, because
  the account is shared across sites; the decision never reads the dialled
  host. Tested: a site's own host cannot weaken the mode.
- **A refusal costs the owner nothing.** The gate runs before
  `AccountThrottle.consume/1`; an attempt refused for want of a check spends no
  budget and runs no bcrypt, so the challenge cannot be used to lock an owner
  out.
- **No enumeration.** The account axis keys on the submitted string, the
  address axis on the caller's own IP; a known and an unknown address are
  refused alike (see the table below). The refusal is never "incorrect
  password".
- **Failed sign-ins across accounts.** `KilnCMS.Accounts.SignInVelocity`
  counts credential failures (wrong password, unknown address) from
  `ThrottleSignIn`'s `after_transaction` hook on both doors, whether or not a
  provider is configured: per submitted address (`AccountThrottle.digest/1`,
  so case variants are one), per network (IPv4 `/24`, IPv6 `/56`) and for
  the installation, in fixed 15-minute windows on the database clock. Counts
  are first-seen claims and additive tallies only: a later sign-in by the
  same address (password, completed reset, second factor, passkey) claims a
  "resolved" key that readers subtract, once per address per window, and
  only for an address that failed in that window (per network, from that
  network). Nothing is decremented. Keys are the submitted string and the
  caller's network, never a resolved account, so a known and an unknown
  address do the same writes (tested with `EnumerationAssertions`). Loopback,
  private, the carrier-grade NAT shared space, unique-local, link-local and
  `TRUSTED_PROXIES` sources are never a network, only installation totals.
  Effects: a network with `network_challenge` (10) unresolved addresses makes
  the browser sign-in ask for the check where the gate already applies
  (`Gate.sign_in_reserving/3`), and the API door too for an IPv6 client
  while `api_sign_in` is on; never for an IPv4 client there, where a `/24`
  is often shared. The installation past `instance_distinct` (50)
  unresolved addresses or `instance_failures` (500) failures records
  `sign_in_velocity_exceeded` once per window cluster-wide and claims the
  platform alert `sign_in_velocity` at most once an hour
  (`KilnCMS.Security.SignInVelocityAlert`, best-effort, after the sign-in's
  transaction). It also puts the installation under pressure
  (`SignInVelocity.instance_pressure/0`, the same condition,
  `instance_over?/3`), read on the browser sign-in only, while the current
  or the previous window is over; each node caches the reading for
  `cache_ms` (5 s, `SignInVelocity.Cache`, one reader per refresh) and a
  node that counts a crossing arms its cache at once. A read that fails is
  no pressure. `instance_challenge` (`KILN_SIGN_IN_INSTANCE_CHALLENGE`)
  turns the challenge off and keeps the alert. Crowd pressure is read on
  every attempt the gate applies to, whatever the account and address axes
  say, so the work never depends on the address typed. It refuses nothing
  and spends no account budget. A check this node cannot run
  (`:overloaded`) for an attempt asked only by crowd pressure is decided as
  during an outage (bounded by `ip_closed_after` and the account budget),
  not refused.
- **Known-device cookie (1.17).** `KilnCMS.Accounts.KnownDevice`,
  `KilnCMSWeb.KnownDeviceCookie`; decision:
  [ADR 0116](decisions/0116-a-browser-that-signed-in-to-an-account-before-is-known-to-that-account-only-and-installation-wide-pressure-asks-every-other-browser-sign-in-for-the-check.md).
  Issued by a browser sign-in that completed every factor; up to three
  entries `{user_id, email_digest, org_id, stamp, issued_at}`, encrypted
  with `Plug.Crypto.encrypt/4` under `secret_key_base` and its own salt.
  It vouches only when the entry's digest matches the address typed
  (`secure_compare`), its org is the request's, it is under 90 days old and
  its stamp (HMAC over id, password hash, TOTP enrolment time, erasure time
  and email) still matches the account's row. It lifts only the network and
  installation axes. `vouches?/4` always runs one decrypt, and reads an
  account's row only for an entry that already names the address typed, so
  a cookie for one account costs the same as no cookie when another address
  is typed (tested with `EnumerationAssertions`). The sign-in page's
  preshow reads only whether the browser holds any entry for the site. The
  value reaches `SignInLive` in its LiveView session, in the page HTML,
  which is why it is encrypted and why the sign-in routes' scope (the one
  behind `:sign_in_allowlist`) pipes through `:no_store`
  (`cache-control: private, no-store`).
- **Races.** Free attempts are spent with one atomic increment-and-compare per
  axis, so a burst at the start of a window cannot all skip the check; at most
  the threshold's worth do.
- **Token binding, enforced by the core.** A provider's pass reports the
  hostname and the action the token was solved for (`{:ok, claims}`), and
  `KilnCMS.Challenge.verify/4`, not the provider, applies them: a hostname
  that is missing or is not one this deployment serves (or one in
  `CHALLENGE_HOSTNAMES`) is `:hostname_mismatch`, and an action that is
  present and differs from the one the widget was drawn for (`sign_in`,
  `register`, `form`) is `:action_mismatch`. Turnstile always reports the
  action, and its provider refuses an answer without one. The request's
  `Host` and a LiveView join URL never vouch for a hostname (tested with a
  forged `Host`). Tokens are single-use at the provider and never cached by
  Kiln.
- **Cloudflare's test keys, development builds only (#2499).** Cloudflare's
  published test keys pass anywhere and report `example.com` and no action,
  so the two rules above refuse them. `test_keys: true` (set in
  `config/dev.exs` only) relaxes them, and only when all five clauses hold:
  the setting is exactly `true`; the build's `:compile_env` is in the
  allowlist `[:dev, :test]`, so a release, or a build that never recorded
  its env, is strict; the provider is the built-in Turnstile module, never a
  plugin's or reCAPTCHA; the site key is one of Cloudflare's test site keys;
  and the secret is one of its test secrets. A real secret therefore always
  gets the full checks, whatever the config says. Under the relaxation the
  hostname must be `example.com` rather than unchecked, Turnstile stops
  requiring an action, and the core still refuses a present action that
  differs. The first such verification on a node logs a warning. A non-dev
  build with the setting present warns at boot that it is ignored; the
  warning reads the setting only, never the secret. Tested: each clause
  failing alone leaves verification strict.
- **A provider's answer is read conservatively.** `:missing` and `:malformed`
  come only from the core's own precheck (absent; not a short printable
  string). A provider that returns either, or any refusal the contract does
  not name, is read as `:invalid`, because a missing token can be admitted
  during an outage and a refused one never can. An unknown unavailable
  reason, any answer outside `{:ok, _}` / `{:error, _}`, a crash, and the
  3-second deadline are `{:unavailable, :crashed}` or `:timeout`, unless this
  node could not run the check (below). A provider can't return that result:
  one that returns `:overloaded`, or any of its reasons, is read as any other
  answer outside the contract. Tested with
  a plugin provider answering `:missing` during an outage: refused, not
  admitted; on a form, refused, not held.
- **reCAPTCHA v2.** Its tokens carry no action, so the action rule cannot
  bind them: a token solved on one of this deployment's pages (a form, say)
  can be spent once on another of its checks (sign-in) within its two-minute
  life. The hostname is still enforced, so the token was solved on a page
  this deployment serves. An answer that carries a `score` (a v3 or
  Enterprise key) is refused as `:invalid`, never admitted on a guessed
  threshold. Google answers a wrong secret with `invalid-input-response`, the
  bad-token code, so a misconfigured reCAPTCHA secret refuses everyone, as
  a Turnstile one answered with a `400` does, but the log can't name the cause at once.
- **Fail rules.** A provider refusal never admits. "Unavailable" (timeout past
  the 3-second deadline, transport error, `5xx`, `429`, malformed answer,
  unreadable secret, a secret named as wrong in a `200`, crash, each except as the next item says)
  admits a sign-in until the account's own budget refuses or the client address reaches `ip_closed_after` (20)
  failed sign-ins in the window, and then refuses (`503` on the API). A
  registration is admitted within the `:register` rate limit. A missing token
  is a refusal, except within `outage_window` (60 s) of this node seeing an
  unavailable answer, when it gets the unavailable treatment.
- **A check this node could not run is not an outage.** It has a result of its
  own, `{:error, {:overloaded, reason}}`, outside `:unavailable`. `reason` is
  `:busy` (the check's task could not start, or was stopped; also a built-in
  provider's check stopped at its deadline before its lookup began),
  `:too_many_outbound_requests` (it waited for a `KilnCMS.SafeFetch` slot and
  did not finish), `:lookup_unavailable` (a lookup failed or did not finish,
  gave an address `KilnCMS.Webhooks.SafeUrl` refuses, or was too slow for a
  check that then timed out or crashed) or `:no_socket` (no descriptor, port,
  address or memory left to connect with, or no descriptor or memory left to
  read the secret's file). It never arms or extends the window. The attempt is
  refused as `:unavailable` (`503` on the API, decision `:overloaded`), whatever
  the client address's failure count. The exception is a window already open
  when the check began. The attempt then gets exactly the bounded treatment of
  one with no token. `Gate` reads the window before the check, so nothing that
  happens during it can open the window for that attempt. A failed lookup
  never counts as an outage, because it can't tell this node's DNS from the
  provider's. A pass or a refusal stands, and so does a provider failure once
  every request has its slot and its address and none was short of a socket.
  Tested for sign-in and registration, with the window closed and open, and
  for forms.
  What this doesn't cover is in residual risk 11.
- **Outage probe (#2499).** A total outage takes the widget's script with it,
  so no token is sent and nothing would arm the window. A required sign-in or
  registration with no token, on a node whose window is not armed, may
  therefore send one probe (`KilnCMS.Challenge.probe_outage/1`, called only
  from `Gate`'s tokenless path for sign-in and registration, never for a
  form): a siteverify request with the secret and the fixed token
  `kiln-outage-probe`, nothing else (no `remoteip`, whatever
  `send_remote_ip` says). Its answer is classed like a token's. `:timeout`,
  `:transport`, `:http_status`, `:malformed_response` or `:not_configured`
  arms the window and that attempt is decided as during any outage; any
  real answer arms nothing; `:crashed` (the probe's own task failing) and a
  probe this node could not run (above) never arm it, because they say nothing
  about the provider. The second leaves the attempt refused for want of a
  token, and the probe stays used for the interval. One CAS on a boot-created
  `:atomics` slot (`KilnCMS.Challenge.OutageProbe.claim/1`) is both the rate limit and the
  single flight: at most one probe per node per `outage_probe_interval`
  (30 s, floored at twice `deadline`), the winner waits under the same
  3-second deadline, every other request is answered at once. No probe while
  the window is armed, within the interval of a real provider answer to a
  sign-in or registration (form answers do not count, so anonymous form posts
  cannot hold the probe off), for a client address past `ip_closed_after`, or
  for a plugin's provider (its `verify/2` is never called for a token nobody
  sent). `outage_probe: false` turns it off. The claim: the probe arms only
  when a junk-token attempt would itself be admitted fail-open at that
  moment, because it is that request, sent by Kiln; it adds no bypass.
  Tested: a healthy provider and 100 concurrent tokenless sign-ins give one
  probe and 100 refusals; the request's fields are exactly the secret and the
  probe token.
- **Outbound call.** Through `KilnCMS.SafeFetch` (`KilnCMS.Challenge.Transport`),
  which a provider receives as the `:post` function: to
  `challenges.cloudflare.com` for Turnstile and
  `www.recaptcha.net/recaptcha/api/siteverify` for reCAPTCHA (never
  `www.google.com`, so an egress allowlist needs one host per provider). No
  redirects, no retries, a 16 KB cap, 1 s connect and 2 s receive timeouts,
  the whole call bounded at 3 s in an unlinked task. Its requests wait for an
  outbound slot for at most a third of that deadline between them, and never
  more than 500 ms, counted from when the check starts. An HTTPS connection
  pinned to an IPv4 address, on OTP's default socket backend, goes to that
  address with no second lookup. TLS still checks the provider's host name.
  The CA certificates are loaded at boot when the operator has a provider
  configured. Boot waits up to 2 s, and only logs a warning if they can't be loaded or take
  longer. The secret is read from
  `KilnCMS.Keys` only at verification (a token's, or an outage probe's,
  before the bounded call in both) and never logged; the client address is
  sent only with `send_remote_ip`, and never in a probe.
- **Content-Security-Policy.** `script-src`, `frame-src` and `connect-src`
  on the `:browser_auth` pipeline gain the provider's declared sources only
  while a challenge can be shown; the header is byte-identical otherwise,
  and also when the named provider is unknown or fails conformance (tested).
  Turnstile adds `https://challenges.cloudflare.com` to `script-src` and
  `frame-src`. reCAPTCHA adds `https://www.recaptcha.net/recaptcha/` and
  `https://www.gstatic.com/recaptcha/` to `script-src` and
  `https://www.recaptcha.net/recaptcha/` to `frame-src`, path-scoped. It is
  loaded from `www.recaptcha.net` because `www.google.com` serves JSONP
  endpoints that are a known way round a strict policy; no policy ever names
  `www.google.com` (tested). Checked in headless Chromium against the
  development server: `/sign-in`, `/register`, a form's page and its embed
  raised no violation with those sources. No inline script: the `Challenge`
  hook loads the provider's script.
- **Plugin providers.** A provider is compile-time plugin code
  (`c:Kiln.Plugin.challenge_providers/0`), as trusted as any plugin: it runs
  in the VM and sees the secret and each token in `verify/2`. What the core
  limits is what reaches the page and the decision. The provider is resolved
  once per node and id and checked with
  `Kiln.Challenge.Provider.conformance/1`: `script_url` must be `https://`,
  without credentials, fragment, whitespace or quotes, and covered by one of
  its own `script_src` entries; every CSP source must be
  `https://host[:port][/path]`, with no wildcard, keyword, quote, `;` or `,`,
  so a provider cannot inject a directive or `'unsafe-inline'`; render
  options must be JSON and may not set `sitekey` or the callbacks. A
  provider that fails, raises, or that no plugin registered, leaves the
  feature off with a boot warning, never on with a guessed policy. Request
  paths read only the memoised descriptor, so `widget/0` or `csp_sources/0`
  cannot slow or crash a page; only `verify/2` runs per attempt, under the
  deadline. A built-in id (`turnstile`, `recaptcha`) always resolves to the
  built-in, and `mix kiln.plugins.doctor` flags a plugin that claims one.
  Residual: once the operator names a plugin's provider, its sources are
  added to the `:browser_auth` policy, which includes the console host's
  sign-in, and its script runs there; a conformant source can still be an
  origin the operator would not otherwise trust. Choosing it is the
  operator's act, as choosing to install the plugin was.
- **Secrets in transit and logs.** `challenge_token`,
  `cf-turnstile-response`, `g-recaptcha-response` and the forms'
  `_kiln_challenge` are in `:filter_parameters` and the Sentry scrubber; the
  argument is `sensitive?` on both sign-in actions. A plugin provider's own
  `response_field` is added to the Sentry scrubber from the registry, and to
  the request log's filter at boot, once the plugins are loaded (#2508):
  Kiln compiles its own list (`config :kiln_cms, :filter_parameters`) with
  every provider's field into Phoenix's `:filter_parameters`. An operator who
  sets Phoenix's key directly keeps it unextended; a boot warning
  (`challenge_response_fields`) then asks them to add the field, and another
  (`filter_parameters_kiln`) names each entry of Kiln's own list theirs
  misses, such as `email` (#3843), and asks them to move the list to
  `config :kiln_cms, :filter_parameters`.
- **Residual risks.**
  1. **Outage as a bypass, bounded.** An attacker who can make verification
     fail (a network position between Kiln and Cloudflare, or a provider
     incident) gets attempts without a check, up to the account budget per
     address and `ip_closed_after` per client address. Rotating addresses
     defeats the second bound; the first still holds. The
     `kiln_cms.challenge.decision.count` `fail_open` share shows it.
  2. **A secret that can't be read fails open.** Only a missing secret
     *source* is logged at boot. One that can't be read later makes every
     verification "unavailable" (`result: :not_configured` in the verify
     metric), which also arms the outage memory, so missing tokens are
     admitted within the bounds above, and is logged. So does a *wrong* secret
     that the provider names in a `200` answer. Neither provider answers that
     way today, and then a wrong secret fails closed: Turnstile names it in a
     `400`, which refuses every check and is logged (#4016); reCAPTCHA answers
     with the bad-token code (see reCAPTCHA v2 above).
  3. **Shared addresses and networks.** Everyone behind one NAT shares the
     address axis (an IPv6 `/64` is one client): more than `ip_threshold`
     failures there challenge everyone for the window, and during an outage
     `ip_closed_after` failures refuse password sign-in for the whole
     address. On the browser sign-in everyone in one `/24` or `/56` also
     shares the network axis (on the API door, IPv6 clients in one `/56`):
     `network_challenge` different addresses failing there and not signing
     in challenge everyone there without a known-device cookie for the
     window, and anyone in that network can cause it. A proxy whose public address Kiln
     does not trust (`TRUSTED_PROXIES` unset) makes every visitor one
     network. Passkeys and magic links still work.
  4. **The outage memory is node-local.** Each node decides for itself whether
     a missing token means "down"; on a cluster, a node that has not yet seen
     the outage refuses missing tokens until its own probe arms it: up to
     `outage_probe_interval` (30 s) after its last probe, or after its last
     real answer to a sign-in or registration. With a plugin's provider there
     is no probe, and missing tokens are refused until a submitted token comes
     back unavailable.
  5. **The API failure count is shared.** Failed `POST /api/auth/sign_in`
     attempts count toward the address's failure count even with
     `CHALLENGE_API_SIGN_IN` off, so API traffic from an address can bring the
     browser's outage closed point nearer. They do not spend the browser's
     free attempts, but they count toward their network and the
     installation, so they can make the browser sign-in on that network, or
     everywhere, ask for the check. With the check on, API attempts also
     count toward the account-wide count the browser's 3 free attempts are
     read from.
  6. **Solvers.** A paid CAPTCHA-solving service passes the check; it raises
     the cost of a run, it does not stop one. The per-account budget remains
     the limit.
  7. **Thin, wide guessing.** Failures spread across many accounts and
     networks, each network under `network_challenge`, are asked for the
     check on the browser sign-in once the installation is past
     `instance_distinct` or `instance_failures` (with a usable provider and
     `instance_challenge` on). Below those thresholds they are not, and
     what remains past them: the API door is asked per account, per client
     range and per IPv6 network only, never for installation-wide pressure;
     with no provider, or `KILN_SIGN_IN_INSTANCE_CHALLENGE=false`, the
     installation is alerted on and nothing is challenged; and a browser
     holding a known-device cookie for an account is not asked for crowd
     pressure on that account. The per-account budget remains the limit
     there. The counts are per node while the database cannot answer, the
     installation reading is up to 5 s late per node, and a rolling deploy
     counts only on nodes already upgraded.
  8. **Third-party script.** When the widget is shown, the provider's script
     runs in the sign-in page's origin, which is the console's own origin
     when someone signs in on the console host. The policy admits only the
     provider's declared sources (one origin for Turnstile, two path-scoped
     ones for reCAPTCHA), and only on the auth pages and on responses that
     draw a form's widget (below).
  9. **reCAPTCHA cross-check reuse.** As above: a v2 token is not bound to
     sign-in, registration or a form, so one solved for any of them passes
     once on another within two minutes. Turnstile tokens are bound.
  10. **No `remove` in reCAPTCHA.** reCAPTCHA has no `remove`: a widget LiveView
     replaces stays in the script's own bookkeeping until the page unloads.
     Harmless (its element is gone).
  11. **Some faults on this node still look like the provider's, and the ones
     that don't refuse people.** The cases above are the only ones told apart.
     Any other fault on this node can still count as the provider failing, and
     open the window, within the bounds above:
     - a network this node can't reach (`:enetunreach`, `:ehostunreach`) or a
       connection it may not make (`:eacces`, `:eperm`). With an IPv6 address
       and no usable IPv6 network, the operating system can answer
       `:eaddrnotavail` instead, which is `:no_socket`. That comes from how
       operating systems behave in general; it wasn't reproduced;
     - a token's check that crashes with none of the reasons above, or a crash
       in checking the hostname after a pass (`:crashed`). That includes a
       check that can't load the CA certificates because the boot load failed,
       found none or hadn't finished. OTP's error doesn't settle why a load
       failed, so it's never `:no_socket`;
     - a secret that can't be read for any other reason, such as a missing file
       or one Kiln may not read (`:not_configured`);
     - a check stopped at its deadline (`:timeout`) after a quick lookup, before
       it waited for a slot or sent its request;
     - a plugin's provider stopped at its deadline before it looked up a host
       (`:timeout`), since it may do something else first. Nothing a plugin
       does outside the core's `:post` is counted;
     - a second lookup, which isn't counted: a connection to an IPv6 address,
       or one made with OTP's `socket` backend, may look its address up again.

     The refusals have a cost. While a node can't run checks, sign-ins and
     registrations that need one are refused there, unless its window was
     already open. The provider's own DNS failing has the same effect. A
     refusal doesn't use up the account's budget. Other ways of signing in
     never ask for a check, but can depend on what failed. A plugin's provider
     whose process exits as `:shutdown`, `{:shutdown, _}`, `:killed` or
     `:noproc`, for example along with a process it is linked to, is `:busy`
     (or `:too_many_outbound_requests` if it waited for a slot), so a real
     outage there can be refused instead of opening the window.
     `kiln_cms.challenge.decision.count` shows the refusals as `overloaded`, and
     `kiln_cms.challenge.verify.stop.count` gives the reason.
  12. **A blocked widget with a healthy provider.** A visitor whose widget is
     blocked locally (a content blocker, a network that blocks the provider
     for browsers only) gets no help from the probe: the server reaches the
     provider, the probe is `:healthy`, and the attempt is refused. The
     fallback line offers the other ways in.
  13. **Installation-wide pressure can be kept on by anyone.** About
     `instance_distinct` (50) failed sign-ins on made-up addresses every
     window keep it on, and with it a check on every browser password
     sign-in that carries no known-device cookie for its address. Someone
     whose browser cannot show the widget (no JavaScript, a content
     blocker, a site domain not on the provider's key) then cannot use a
     password. The ways in that remain are a known-device cookie, a
     passkey, a sign-in link, single sign-on, and the operator's
     `KILN_SIGN_IN_INSTANCE_CHALLENGE=false`. Accepted: the check refuses
     nothing on its own, and the cost falls on browsers that have not
     signed in to that account before.
  14. **A known-device cookie outlives sign-outs.** Its stamp covers the
     password, the authenticator-app enrolment, erasure and the email, not
     passkeys or sessions, so a person's own **Sign out of all other
     sessions**, a platform admin's **Sign out everywhere** for the account,
     a site's **Sign out everyone** and **Sign out everyone on every site**
     leave it vouching. It signs nobody in and restores, for its own
     account only, what that account had before crowd pressure began; a
     password change, the remedy for a compromised account, voids it.
  15. **A cookie holder can tell that a credential changed.** A browser
     holding a cookie for an account can see whether it is still asked for
     the check under pressure, and so learn that the account's password,
     authenticator app, email or erasure state changed since it signed in.
     It already knew the account existed, having signed in to it.
  16. **Crowd-only overload fails open.** A node too busy to run the check
     admits an attempt asked for only by crowd pressure, within
     `ip_closed_after` per client address and the account budget, so
     loading a node can lift the crowd checks there. That gives up nothing
     the account and address axes held before crowd pressure was read; an
     attempt either of them asked for is still refused.
  17. **A `window` longer than an hour weakens the hysteresis.** Tally rows
     outlive their window by `ThrottleStore.count_grace/0` (1 h), so with a
     longer `window` only the current window is read, and installation-wide
     pressure ends when the window it was over in ends.

#### Files attached to form entries

#2263: an anonymous visitor can send one file per **File upload** field of a
public HTML form ([Take a file on a form](forms.md#take-a-file-on-a-form)).
`KilnCMS.Forms.Uploads`, `KilnCMS.Forms.UploadBudget`, `KilnCMS.Forms.Files`,
`KilnCMS.CMS.FormFile`, `KilnCMS.CMS.Changes.AttachFormFiles`,
`KilnCMS.Forms.FileSweepWorker`, `KilnCMSWeb.FormFileDownloadController`.

- **Who can send one.** Anyone, with no account, through `POST /forms/:slug`
  (and its language-prefixed and embedded variants). `POST /api/forms/:slug`
  takes none: it refuses a form with a required file field
  (`file_upload_unsupported`) and a file sent for an optional one.
- **Nothing reads a file before the cheap refusals.** In order: the schedule
  and the honeypot; every other field; each file's real size on disk (never
  the declared one) and its type by its first twelve bytes; 8 MB for the
  submission; the human check; whether the form is already full; the byte
  budgets. Only then is a file scanned. Every file is checked and scanned
  before the first is stored, so a refused second file leaves no first one.
- **A file needs a passed check, always.** A form takes a file only while
  it is held to a human check a visitor can complete
  (`Uploads.human_check_enforced?/1`): the form asks for one, the operator
  has not turned the check off for forms, and a provider is set up and
  usable. A submission without a file may be held when its check was not
  passed (ADR 0021); one with a file is refused instead, also when the
  provider could not be asked. Holding it would scan and store whatever
  anyone sends without solving the check, for as long as Spam is kept. A
  form that is not held to a check takes no file: uploads are off for it,
  as below. So no file reaches the scanner, the store or a byte budget from
  a sender who has not passed a check. The form saves in that state, the
  builder says so on the file field, and the Security posture check
  `core.form_file_uploads` counts such forms.
- **Volume.** The endpoint reads at most 8 MB of files per request and
  answers 413 past it. `:form` admits 20 requests a minute per address, which
  alone would be 160 MB a minute of scanning, so bytes have budgets of their
  own: 40 MB a minute per address (`form_upload_bytes`) and 2 GB in ten
  minutes per form (`form_upload_form_bytes`), charged with real sizes before
  anything is read, and only after the check is passed. Both are node-local flood ceilings: a cluster admits
  that much per node. The scanner's own cap (4 scans at once, 16 waiting,
  per node) still applies.
- **Attached in the entry's own transaction.** The files are stored first
  and linked by the create itself; a refused entry releases them
  (`FormFile`'s `:release`, the `:forms` actor only), and the sweep deletes
  them about a minute later. The form pipeline still can't delete a file.
- **Uploads off.** With no scanner, no usable `qpdf` or no private storage,
  and on a form that is not held to a human check, an optional file field
  is not drawn and a form with a required one is closed. A file posted for
  the optional field anyway is refused unread. Asked when the form is
  drawn and again at the submission, which decides. A scanner that is set up and down closes nothing: each file is
  refused with "try again later".
- **What an answer gives away.** A file the scanner refused reads like a
  damaged one ("couldn't be accepted. It may be damaged or unsafe"), and no
  signature name reaches the visitor. A form closed because it can't
  take files says so, with a fixed text that doesn't say what is missing:
  so a visitor learns that this form can't take files now, and not whether
  it lacks a scanner, `qpdf`, storage or a human check. The reason is shown in the builder
  only. Accepted: the alternative, a form that looks open and refuses every
  file, costs every real visitor an upload.
- **What leaves with the entry.** The file's cleaned name, in `data`. The
  notification email, the autoresponder, the `form.submitted` webhook and
  the CSV export carry that name; none carries the file or a link to it.
  There are no signed links. Telemetry (`[:kiln_cms, :forms, :upload]`)
  carries the result alone, and no log line has a file name or storage key.

- **What is taken.** PDF, `.docx`, `.xlsx`, `.pptx`, JPEG, PNG, GIF and WebP, by
  the file's bytes, up to 5 MB. Macros, encryption and the old Office formats
  are refused. A malware scan is required: with no scanner, or one that gives no
  answer, every file is refused. The scan runs before `qpdf` or libvips opens the
  file, and again on the bytes that are stored, which `store/3` compares by
  SHA-256.
- **What an admin gets.** Always a download, with `nosniff`, `no-store` and a
  `sandbox` policy; never a page or a preview. A clean scan is no promise:
  signatures lag, and a document can still carry a link to a phishing page.
- **Who gets it.** Admins of the site. All others get a 404, as for an id that
  doesn't exist. Every download is recorded, best effort.
- **A row is a capability**: it names a private file to serve and to delete. So
  no person can write one, and the pipeline that takes uploads can't delete.
- **Left over.** A macro-free Word file can name a template at another address,
  which Word may fetch, macros included, when an admin opens it. Ordinary files
  made from a company template do the same, so it isn't refused.
  Author and company names inside Office files are not removed.
  Copies in backups and in a versioned bucket outlive an erasure (see
  [Data flows](data-flows.md)). A file missing from a store Kiln can't confirm
  keeps its row, with the visitor's file name cleared.

#### Human verification on public forms

`KilnCMS.Challenge.Gate.form/3`, `KilnCMS.CMS.Validations.ChallengeAvailable`,
`KilnCMS.CMS.Changes.ScoreFormSubmission`, `KilnCMSWeb.FormController`.

- **Who sets it.** `Form.challenge` (`:off` by default, or `:always`) is a
  site admin's, per form: a form with it off exposes only that site's inbox
  (the ADR 0018 test). The operator's ceiling is `CHALLENGE_FORMS` and the kill
  switch; a usable provider, theirs or the site's own, is needed too. It is refused on write while forms cannot ask
  (only when the write changes `challenge`, so a form already on still saves
  and can be switched off) and clamped on every read
  (`KilnCMS.Challenge.form_required?/2`). Form writes stay admin-only; the
  system actor cannot write it. Tested per role and across sites.
- **With a file, refused, not held** (#2263). What follows holds a
  submission without a file. One with a file is refused unless the check
  was passed: see the section "Files attached to form entries".
- **Held, not refused.** No token, a token solved on a host this deployment
  does not serve, a token the provider could not check (timeout,
  transport, `5xx`, `429`, crash, unreadable secret) and a check this node
  could not run are all *held*: stored
  as `:spam` with the threshold added to the score, so no notification,
  autoresponder, `form.submitted` webhook or experiment conversion. Holding is
  in the scorer, not a registry check, so a plugin cannot unregister it. Only
  a refusal the provider gave (invalid, expired, malformed, wrong action) is
  refused, with a `422`.
- **No outage bypass.** Unlike sign-in there is no fail-open: a missing token
  is held even during an outage, and so are a token the provider could not
  check and a check this node could not run. An attacker who provokes
  "unavailable" (a burst that draws `429`s) gets their submissions stored as
  spam, not acted on.
- **Order.** Inactive form, honeypot, field validation, then the check. A
  tripped honeypot is discarded without calling the provider and answers
  `200` with `"verified"` when any token was sent and `"held"` when none
  was. That matches a real submission except for a token the provider would
  refuse: with the honeypot empty, a junk token is a `422`, so a bot that
  sends junk can tell the two apart. A field error does not spend the token.
- **Token binding.** The same `KilnCMS.Challenge.hostname_allowed?/1` rule as
  sign-in, on both `POST /forms/:slug` and `POST /api/forms/:slug`: a host
  this deployment serves or one in `CHALLENGE_HOSTNAMES`, never the request's
  `Host`. With a site's own keys it is narrower (next item). The embed's `embed_origins` are not accepted hosts: the widget runs
  inside the iframe, on the site's own host. A provider that reports the
  action (Turnstile) must report `form`, so a sign-in token cannot be
  replayed on a form, nor the reverse; reCAPTCHA v2 reports none (residual
  risk 9 above). A mismatch is
  held, not refused, and logged at most once a minute per node with the host
  the provider reported (a config cause, almost always a headless site).
- **A site's own keys (#2505).** `KilnCMS.CMS.SiteChallengeSettings`, read only
  through `KilnCMS.Challenge.SiteSettings`: a site admin, on a hosted
  deployment a tenant, sets the provider and keys that site's forms use. Never
  sign-in or registration, which read the operator's configuration alone.
  - *Ceiling.* `CHALLENGE_FORMS=false` or the kill switch refuses a save that
    sets or changes keys and leaves saved ones unused. Turning the check off
    and removing the keys are still allowed.
  - *Script.* The provider is a closed list: the built-ins, and the plugin's the
    operator names. Its script runs only on that site's own pages that draw a
    form that asks. This holds with no operator provider too, so by default a
    site admin can add Cloudflare's or Google's script to their own public
    pages; `CHALLENGE_FORMS=false` rules it out.
  - *No SSRF.* A site chooses a provider id and two keys, never a URL. The
    verification endpoints are the built-ins' own, or the named plugin's code.
  - *Secret.* Encrypted by `KilnCMS.Keys.Vault`, together with its provider's id,
    so it can't be used for another provider. Never read back into the form.
    There is no env-var or file source: a tenant who could name one could have
    the operator's secrets sent out. Changing the provider drops it, so a
    co-admin can't send a secret they were never shown elsewhere.
  - *Tokens.* Accepted only from the site's own hosts and
    `CHALLENGE_HOSTNAMES`, not another site's. The secret is read again for
    each check and used only if the provider and site key stored with it are
    still the ones this node is checking for; if not, the entry is held.
  - *Unusable settings hold.* An unreadable row, a provider that is gone, or a
    secret that doesn't decrypt or that Turnstile refuses, holds every entry. It
    never becomes "not required" or the operator's keys. A wrong reCAPTCHA
    secret refuses everyone instead, as for the operator. Except for the
    unreadable row, which passes by itself, the site's admins get one
    `form_check_unusable` alert per save of the settings (#4017), so entries
    aren't pruned from Spam unseen. Its event names the reason and the form,
    never a key or anything of the submission.
  - *Cache.* The mode, provider and site key (all public) are cached for five
    minutes and dropped on every node by a save. The secret is never cached. A
    page drawn while the row can't be read is `private, no-store`, so a shared
    cache can't go on serving a form without its widget.
  - *Isolation.* A site's failures never open sign-in's outage window, and its
    refused reCAPTCHA answers are counted apart from the operator's and every
    other site's. A site's checks do share each node's outbound request slots
    with everything else that node sends.
  - *Testing the keys.* The console's test re-asks the update policy, sends the
    secret and a fixed token to a built-in provider only, and is limited to six
    a minute per site and node. It never arms the outage window.
- **Content-Security-Policy.** Widened with the provider's origins only on a
  response that draws a form's widget: a delivered page whose blocks (or an
  experiment variant's) render a form that asks, `/forms/:slug`, and a
  non-embedded refused re-render. The embed policy adds the provider to
  `script-src` and an explicit `frame-src 'self' <origin>` only for such a
  form. Every other response's policy is byte-identical; tested. The embed's
  mount is a separate same-origin module script
  (`/assets/js/challenge_static.js`), never inline.
- **Not covered.** Fired artifacts (the `data-kiln-form` placeholder is
  settings-independent), previews (render no form), newsletter sign-up and
  any form left `:off`.
- **Residual risks.**
  1. **Held data is still stored.** A script can fill Spam up to the per-IP
     `:form` bucket (20 a minute); spam is pruned after
     `spam_retention_days`.
  2. **Stale pages.** A page loaded or cached (60 s plus 300 s
     stale-while-revalidate) before the check was switched on posts without a
     token and is held. No grace window is offered: held submissions keep
     their data, and a grace keyed on when the page was rendered would admit
     token-less posts for as long as an old render stamp stays valid.
  3. **Outage memory is sign-in's alone.** A form verification the provider
     could not answer never arms the node-local outage memory
     (`KilnCMS.Challenge.verify/4` skips it for `:form`), so a burst of junk
     form tokens that draws `429`s cannot switch on sign-in's bounded
     fail-open. Tested.
  4. **Solvers.** As for sign-in, a paid solving service passes the check.

### Idle timeout and sign out everyone (#2246)

`KilnCMS.Accounts.IdleTimeout`, `KilnCMS.Accounts.SignOutAll`. A site admin
can sign browsers out after a stretch of inactivity, and end every browser
session on the site at once. Admin guide:
[account administration](account-administration.md#sign-people-out-when-idle).

Configured at `/editor/sessions`.

- **Sessions are bound to a site.** A session's token row, and its remember-me
  row, record the site (`tokens.org_id`) they signed in on, or the first site
  that uses them if they predate #2246. The cookies are host-only, so a row
  bound to site A arriving on a host of site B was copied there: it is served
  signed out on B and nothing is written to it, so it can neither be used on B
  nor kept awake from B. A remember-me cookie's signature is verified before
  its row is looked at, and every write is also filtered on the account
  (`subject`), so a forged or foreign jti changes no one's row. Why a session
  is bound this way, and what the binding does not cover: [ADR 0090](decisions/0090-a-browser-session-is-bound-to-the-site-it-signed-in-on-and-is-signed-out-on-another-sites-host.md).
- **Last activity is the database's clock.** `last_used_at` is written by and
  compared with Postgres `now()`, never a node's clock, and the expiring
  UPDATE repeats the idle test in its `WHERE`, so a tab that kept the session
  awake a moment earlier wins the race. Idle time is measured from no earlier
  than the policy's last save (`policy_changed_at`), so enabling or shortening
  the timeout signs no one out for past inactivity. That stamp is the saving
  node's clock: skew between nodes shifts the grace by the skew.
- **Public pages stay cache-safe.** On `:browser` an expired session is served
  signed out without writing the session or a cookie (#699); the session and
  remember-me cookies are dropped only on `:browser_auth`. On
  `:media_transform` the check only reads.
- **A tier that cannot be read.** Where the timeout depends on the account's
  tier, and in the second-factor gate, a membership the database did not
  answer for leaves the gate undecided. The request is never let through as
  signed in: a public delivery route serves that one request signed out, with
  the session, its token and the cookies untouched and the response `private,
  no-store` (`KilnCMSWeb.UnreadableMembership`); every other route answers
  `503`. A LiveView that is already open keeps its state and asks again within
  about a minute.
- **A tier that cannot be read in the middle of a page's work.** A page or
  component callback that ends in `Scoping.LookupError` puts the page on hold
  (`KilnCMSWeb.AccessHold`); any other error ends it as before. While on hold it
  takes nothing in, and grants read earlier are never used in place of the
  failed read. It asks again every few seconds, and goes on only with a fresh
  answer: if the membership is no longer the same, the page is judged as when a
  temporary role ends. The idle, second-factor and role deadlines keep running. A
  role that ends meanwhile takes the page away at once if the page needs it;
  otherwise the page is judged when the wait is over, before it is drawn or takes
  anything in. Typing and autosaves are asked for again. Clicks, publishing
  included, never are.
- **An open page whose session can't be judged** (its token row, or the tier the
  timeout depends on, could not be read) notes no use until a check says the
  session is active, so no click revives one that is past its timeout. An event
  or a patch asks first, at most once in five seconds per page. Once the session
  is past the site's shortest timeout, as far as the page knows, events and
  patches are dropped, with a notice that nothing is being saved, and messages
  and async results wait (`KilnCMSWeb.PageHold`), so nothing draws the page; the
  text stays in the browser, and the content editor sends it again when the
  session proves active. If it proves over, the page leaves. Only when it ended
  by going idle does an autosave of text the page had taken in before run first.
  The account and its membership are read again for it, so it is refused when
  they can't be read or access has gone. After a sign-out from elsewhere, "sign
  out everyone", a changed password, a missing token, an owed second factor or
  an ended role, nothing is written. Where every tier would get the same verdict it is acted on at once.
  Until the shortest timeout, events still act but are not noted. An upload in
  progress is not held.
- **Sign out everyone.** One transaction revokes every session, remember-me and
  two-factor hold row bound to the site, writes a watermark
  (`SiteSessionPolicy.sessions_revoked_at`) and records `all_sessions_revoked`.
  A row bound to no site that predates the watermark is revoked the next time
  it is used on this site's host, for as long as such a row could still be
  alive: the longest of the session token's lifetime, the remember-me
  token's and a two-factor hold's (30 days today), derived from the sign-in
  configuration (`IdleTimeout.watermark_horizon_seconds/0`), so raising one
  widens it. The
  token writes that bind a row to a site read the watermark in the same
  statement, so such a row cannot escape by being used first. Other sites are
  never reached.
- **Sign out everyone on every site (#2491).** `KilnCMS.Accounts.InstanceSessions`
  `:sign_out_everyone`, run by `KilnCMS.Accounts.SignOutEveryone`. Platform
  admins only, by effective role (a live temporary grant counts), enforced by
  the action's policy: a site admin, an API-key actor (whoever owns the key), a
  system actor and an anonymous caller are refused, and the console section is
  hidden from them, which is not the control. The typed confirmation is the
  instance host (`KilnCMSWeb.Endpoint.host()`, `PHX_HOST`), trimmed and
  case-folded, and is compared inside the action after the policy, so the code
  interface cannot skip it. One transaction revokes every unexpired `"user"`
  row (browser sessions and headless bearer JWTs), remember-me row and
  two-factor hold of every account, bound to a site or not, minus the caller's
  own session and its remember-me row when asked (`except_session_jti` must be
  the caller's own live session), and records `all_sessions_revoked_everywhere`
  in the instance security log; a failed or skipped write rolls it back. In
  the same transaction it writes a platform notice
  (`all_sessions_revoked_everywhere`, `AlertGate.insert_platform_notice!/1`,
  #3487) that every platform admin gets by bell and email, the caller
  included, with no mute; a notice that cannot be written rolls everything
  back (`SignOutNotAnnounced`). So a hijacked platform session that signs the
  real admins out while keeping its own still reaches their inboxes. No
  watermark is needed: every row is named. API keys and reset, confirmation
  and magic-link tokens are not reached. The rows are first locked `FOR UPDATE`
  in jti order (`Token` `:lock_all_sessions`), the order `Sessions.record_use/3`
  locks a session and its remember-me row in, so a session in use waits rather
  than deadlocking the sign-out; each statement runs under a `SET LOCAL
  statement_timeout` of two minutes (`Sessions.revoke_timeout/0`), past which
  the whole sign-out rolls back and the page says nobody was signed out. The
  per-site *Sign out everyone* takes the same lock pass
  (`:lock_org_sessions`) and the same bound. After commit, eviction
  (`SessionEviction.evict_sessions/2`, `:instance_sign_out_all`) runs in a task
  under `KilnCMS.TaskSupervisor`; a task that cannot be started is logged, and
  the revoked rows still refuse each page and socket on its next request,
  rejoin or re-check. The same task then writes
  `all_sessions_revoked_by_platform` to each site the sign-out reached (any
  revoked row bound to it), with that site's `count` and no actor, IP
  address or user agent, so a site's admins learn that it happened without
  learning which platform admin did it or from where; a raising eviction does
  not skip these writes, and a task that cannot be started writes them
  inline. Residual: (a) two installations with the same `PHX_HOST`
  (both left at `example.com`, say) share the phrase, so the phrase does not
  tell them apart; (b) the site entries are best effort and written after commit: one
  that fails is logged and counted on `[:kiln_cms, :security, :event_failed]`,
  and a node that stops between the commit and the task loses them all, so a
  site admin can see their people signed out with no entry in their log. The
  instance event and the platform notice, both in the transaction, are the
  record; (c) a session row committed between the lock pass and the
  update is revoked by the update but is not counted and gets no eviction
  broadcast: its open pages and sockets close on their next request or
  re-check instead.
- **Fails open.** An unreadable `SiteSessionPolicy` row is logged and treated as
  "no timeout, no watermark" for that request, uncached; an unreadable token
  row leaves the request as it was, and an open page looks again in a minute.
  The site decides the timeout; there is no operator ceiling
  ([ADR 0018](decisions/0018-a-site-may-only-lower-a-deployment-ceiling-refused-on-write-clamped-on-read.md)
  constrains a site only against one).
- **Sockets go with their session (#2490).** Every per-session sign-out (one
  session or all others from *Active sessions*, idle expiry, sign out
  everyone, an unbound row revoked against the watermark, and the browser's
  own **Sign out**) also broadcasts a `"disconnect"` on
  `SessionEviction.session_socket_topic/1`. A `/ws/collab` socket subscribes
  to it because its token now names the session (`"j"`, the jti); a `/ws/gql`
  socket subscribes for the jti of the bearer JWT it was opened with. A collab
  connect is refused for a session that is idle, revoked, bound to another
  site, older than the watermark, expired, not a `"user"` row (a remember-me
  or held two-factor row) or another account's
  (`KilnCMSWeb.CollabSocket.session_refused?/3`), and `CollabChannel`'s
  30-second re-check repeats that check, so a revocation no broadcast reached
  still closes the room, and a session that went idle with no page left open
  is expired from the room (`session_idle_expired`, `surface: "collab"`).
  `/ws/gql` applies no site rule to its bearer, as `/gql` applies none; each
  document re-reads the bearer's row and is refused with
  `extensions.code: "unauthenticated"` once it is revoked, expired or gone
  (`GraphqlLimits.SocketSession`). A signed-in `/ws/gql` socket also re-reads
  that row on a timer in its own process, every 30 seconds
  (`SocketReauth.interval_ms/0`, `config :kiln_cms, :socket_reauth_interval_ms`),
  and closes as the sign-out broadcast closes it once the row is gone, no
  longer a `"user"` row or past its `expires_at` (#3463), so a socket that
  only holds subscriptions ends within one interval of a revocation no
  broadcast reached, or of its JWT expiring. That silent close now records a
  `socket_session_ended` security event in the site's log (#3519): sampled
  (anyone can trigger it by reconnecting with a dead token, so it is capped per
  address per window), written after the socket is closed, with no jti and no
  target id — the event names the session only by `target_type: "session"`. A
  headless JWT, bound to no site, is untouched by idle expiry and sign out
  everyone, as before. Why:
  [ADR 0087](decisions/0087-a-socket-opened-from-a-sign-in-lives-no-longer-than-that-sign-in.md).
- **Cost.** Every signed-in browser request and LiveView mount reads the
  session's token row by primary key, whether or not the site has a timeout,
  because the cross-site rule needs it. Each collab re-check (every 30
  seconds, and every 200th update), each `/ws/gql` document from a signed-in
  socket, and each signed-in `/ws/gql` socket's own re-check (every 30
  seconds, about 33 reads a second per 1,000 open sockets, whether or not
  they are busy) adds one more such read; the collab check also reads the
  site's cached policy. The `/ws/gql` re-check runs in the socket's process,
  so under database pressure its pushes wait behind the read. Anonymous
  sockets, refused connects, and a bad bearer let through as anonymous by
  `KILN_API_REJECT_INVALID_BEARER=false` read nothing.
- **Residual risks.** (1) Not covered by a site's idle timeout or *Sign out
  everyone*: API keys and headless bearer tokens, including a token minted
  with a phished password. A breach response needs a password reset or *Sign
  out everywhere* as well, or the instance-wide sign-out above, which ends
  bearer tokens but not API keys. (2) Sockets, after #2490:
  (a) a collab token minted by a node on the release before #2490 names no
  session; it is still accepted, per account as before, for this release only,
  and lives at most 24 hours after the last such node stops; (b) closed by
  #3463: a `/ws/gql` socket that only holds subscriptions used to keep
  receiving pushes after a revocation whose broadcast never arrived, until it
  sent a document or reconnected, and now closes within one 30-second
  re-check; (c) during a rolling deploy, a node still on the older release
  revokes a session without the socket broadcast, which leaves collab to its
  30-second re-check and `/ws/gql` to its own, and a `/ws/gql` socket held by
  a node on the older release has no re-check at all until that node drains
  and the client reconnects to a newer one; (d) a token row that cannot be
  read fails open on both sockets, as on every other door (the `/ws/gql`
  re-check keeps the socket, re-arms, and — since #3519 — logs one warning per
  node per outage, a node-wide latch that re-arms once a read succeeds again,
  rather than one per socket); (e) a
  collab connect refused by the admin allowlist has already run the session
  check, so it can expire an idle session, as a page load from the same
  address would. (3) A LiveView that rejoins after a network drop or a deploy
  replays each recoverable form's `phx-change`, to the page or to the
  component it targets, and the first replayed event counts as activity, so a
  tab that reconnects just before its deadline can keep an idle session awake
  ([#3474](https://github.com/The-Verscienta/kiln_cms/issues/3474)). The
  content editor's own form no longer counts (#3972). Only the
  cookie's holder can send it. Since #2491, events a LiveComponent handles
  itself (`phx-target={@myself}`) count as activity like a page's own
  (`KilnCMSWeb.IdleSession.ComponentActivity`), which widens this to component
  forms. (4) A node holding a cached policy from before a sign out everyone may,
  for up to the cache's minute and until the cluster-wide bust lands, let an
  unbound pre-watermark session through on a request; binding still refuses
  it, and the next check catches it. (5) Activity is written at most once per
  tenth of the timeout (30 seconds to 5 minutes), so a session can end after
  as little as 90% of the timeout since its real last use. (6) Fail-open,
  above. (7) A collab room counts as activity only through the page: the rich
  text editor pushes its body to the page when its person types. Text from
  other peers is relayed by the one tab that persists the room, as
  `rich_text_mirror`, which is not activity
  ([#3462](https://github.com/The-Verscienta/kiln_cms/issues/3462)), so a
  passive collaborator idles out while others type. The event is the
  client's word: a modified client can still send `rich_text_body` for text
  it did not type, which only keeps its own session awake.

### Two-step sign-in requirement (#2247)

`KilnCMS.Accounts.TwoFactorRequirement`, `KilnCMSWeb.SecondFactorGate`,
`KilnCMSWeb.Plugs.SecondFactorGate`, `KilnCMSWeb.Plugs.SecondFactorBearer`,
`KilnCMSWeb.Plugs.PasskeyStepUp`, `KilnCMS.Accounts.EnrolmentProof`. A site
admin can require a second factor of a role, after a grace period
(`/editor/two-factor`); guide:
[Requiring two-step sign-in on a site](two-factor-auth.md#requiring-two-step-sign-in-on-a-site);
decision: [ADR 0030](decisions/0030-the-second-factor-requirement-fails-open-and-only-a-freshly-verified-admin-changes-it.md).

- **What it stops.** A stolen password of a covered account with no second
  factor used, after the deadline, for anything but setting one up: every
  door asks the site the request resolved to. The browser sign-in
  (`AuthController.success/4`, every strategy) lands a held account on
  the setup page, recording `second_factor_required` once; `:browser` redirects every later
  request there (`302`, `private, no-store`, no session or cookie written, so
  #699 holds); every signed-in LiveView halts on the disconnected and the live
  mount and follows the policy and the deadline while open; the headless
  sign-in answers `403` and revokes the minted token; a JWT is refused on
  every `/api`, `/gql` and `/api/feed` request, at the `/ws/gql` connect and on
  each document, and at the `/ws/collab` connect and its 30-second re-check.
  A save that holds people at once evicts their sockets
  (`KilnCMS.Accounts.SecondFactorEviction`).
- **The setup page is kept off site hosts.** `/account/two-factor` is served
  only on the main host (`PHX_HOST`) and console hosts
  (`SecondFactorGate.setup_host?/1`). On a tenant site host the
  `live_session`'s first hook after the site is resolved
  (`:second_factor_setup_host`) redirects it to the main host's page before
  sign-in is checked, and every door that holds an account there (sign-in,
  `:browser`, the LiveView gate) sends it to that URL, with no `return_to`.
  Two reasons: a site host is the origin a site administrator's code
  injection runs on ([residual risk 16](#residual-risks)), so a page that adds,
  replaces and removes a member's factors must not share it; and a passkey cannot be
  registered there (`WebAuthn.ceremony_host?/1`). Cookies are host-only, so
  the account signs in again on the main host. An account in its grace
  period that signs in on a site host is not sent away; the grace banner and
  `/account`'s **Two-step sign-in** card link to the main host's page. On the
  main host the page judges the default site's requirement, so a reader held
  by another site does not see that site's billing and export controls
  there.
- **A passkey-only account's password.** Past the deadline a passkey-only
  account's first factor stops at the passkey step-up on a host where WebAuthn
  runs and is refused (token revoked, `second_factor_required` recorded with
  `passkey_host`) on a site's own host. A session that signed in with the
  password before the deadline, or that a remember-me cookie restores, is
  turned back into a pending passkey step-up on `:browser_auth`
  (`Plugs.PasskeyStepUp`); a JWT or a collab token minted from such a session
  is refused. `ThrottleSignIn` does not forgive the sign-in budget for a
  password that stops at the step-up.
- **Enrollment by whoever holds only the password.** The setup page is what a
  held account can reach, so a password thief reaches it too. A session that
  signed in with only a password (or a remember-me cookie, or an unknown
  method) at or after the earliest deadline of any site holding the account
  must confirm a six-digit code mailed to the account's address before
  `:confirm_totp` or `Passkey :register` succeeds. The check is in the actions
  (`Changes.RequireEnrolmentProof`), which re-decide from the session and fail
  closed without one; the code is an HMAC in the LiveView's memory, bound to
  the account and the session token, budgeted 3 mails an hour per address and
  charged to the shared five-per-15-minutes second-factor budget before the
  constant-time compare. Every factor added still mails the owner.
- **The policy cannot be weakened by a password.** Every save needs the saver's
  own second factor, verified within 15 minutes or by a code, and the policy
  page is behind the gate it configures.
- **API keys are exempt** by design: they carry no second factor and are not
  held anywhere. A held person's keys keep working.
- **Residual risks.**
  1. **The operator's way in turns the requirement off.**
     `KilnCMS.Release.second_factor_requirement_off/1` runs as the `:operator`
     actor from a shell on the release, sets the requirement to off and
     nothing else, and is recorded with `via: "console"` and no person.
     Whoever has a shell on the release can use it; that access already
     outranks every in-app control.
  2. **Rolling back past the enforcement drops it silently.** An older
     release ignores the policy table: nobody is held and held JWTs work
     again, with no warning. The changelog's upgrade note says so.
  3. **No working mail relay skips the email step.** A deployment with no
     outgoing mail server (and a site with no relay of its own, or one whose
     password cannot be decrypted) records `proof: "email_skipped_no_relay"`
     and lets a password session add a factor; the owner's "factor added"
     email needs a relay too. A relay that fails transiently never skips.
  4. **Two removals racing for the last two factors.** The last-factor check
     (`Validations.KeepsRequiredSecondFactor`) counts factors when the
     changeset is built, so two concurrent removals of an account's last two
     passkeys can both pass. The account then has none, and the gate holds it
     until it sets one up again.
  5. **Fails open.** An unreadable policy is read as off, logged and not
     cached (ADR 0030): while the read fails, nobody is held.
     An unreadable *membership* does not: whether the requirement covers the
     account is then unknown, and the sign-in or request fails, or a public
     page is served signed out
     ([Affiliation is fail-closed](granular-rbac.md)). An account already held
     stays held when it cannot be read again.
  6. **The emailed code proves the mailbox, not the person.** An attacker who
     holds both the password and the mailbox enrolls their own factor; the
     owner's notice goes to the same mailbox.
  7. **A held account can still reach** billing, the export of its own data,
     sign-out, the setup page and pages that read nothing of the account
     ([What a held account can still reach](two-factor-auth.md#what-a-held-account-can-still-reach)).
  8. **Second factors are managed only on the main host and console hosts.**
     With no `KILN_CONSOLE_HOST` the console, `/editor/settings` included, is
     served on every site host, the injection origin of residual risk 16.
     There, `/editor/settings` draws no factor controls and refuses every
     factor event server-side (adding, confirming or removing a passkey or
     the authenticator app, regenerating recovery codes), because an injected
     script sends the page's events itself; it links to the main host's
     `/account/two-factor` instead (`KilnCMSWeb.SecondFactorGate.setup_host?/1`,
     the same rule as that page). A passkey registration is also pinned to
     the host the page was served on: with `attestation: "none"` the
     `clientDataJSON` origin is whatever the client writes, so
     `KilnCMS.Accounts.WebAuthn.register_passkey/4` refuses a ceremony served
     on a host passkeys are not registered on, and one whose reported origin
     names another host. What is left:
     - **The main host is the default org's site.** With no console host,
       `PHX_HOST` also serves the default org's public pages, so its
       code injection is same-origin with factor management there. On a
       single-org deployment that is the operator's own script; on a
       multi-org one, a console host closes it.
     - **A site-only editor has fewer controls without a console host.** The
       main host resolves to the default org, so an editor of another site
       cannot open `/editor/settings` there. `/account/two-factor` adds an
       authenticator app or a passkey and removes passkeys, but turning the
       app off and regenerating recovery codes need a console host.

### Site invitations (`/auth/invite/:invite_token`, #2135)

A platform admin invites an address to a site from `/editor/team`, and a
standing site admin to their own site from `/editor/registrations` (#2451); the invitee
opens the mailed link and sets up an account, or adds the site to the account
they have. The link is the only credential, so this is a bearer token that
creates an account and grants a site tier.

- **The token.** 32 random bytes, URL-safe base64, mailed once. Only its SHA-256
  is stored (`invitations.token_hash`), so a database read or a backup cannot
  rebuild a link. Single use: accepting destroys the row in the same
  transaction as the account and membership, and both accepts re-read the row
  by token under `FOR UPDATE`, so two submits of one link serialize and the
  second finds nothing. A resend rotates the token and revoking destroys the
  row; either way the old link names nothing. Usable for 7 days.
- **Opening is not accepting.** The page only peeks at the token on `GET` and on
  the socket mount; nothing is written until a button is pressed. A mail
  scanner or link previewer that follows the link changes nothing.
- **Every write is system-only.** `User` `:register_with_invitation` and
  `:accept_invitation_with_password`, and `Invitation` `:by_token`, `:consume`
  and `:accept_existing`, are `forbid_if always()` and refuse any actor-carrying
  call in their own change or preparation, because the platform-admin bypass
  would otherwise pass them ([policy-matrix.md](policy-matrix.md)). The email
  of a new account is taken from the invitation row, never from input.
- **Pre-registered accounts (pre-hijack).** Anyone can register an unconfirmed
  account for any address. So an unconfirmed account is never added to a site
  directly: the Team page invites it instead, and accepting sets a new
  password, confirms the account, revokes every token it held, signs out its
  sessions and clears a display name the first registrant chose. It also
  forgets every other credential the first registrant could have set up
  (#2453, `Changes.ForgetPriorCredentials`): two-step verification (the live
  secret, recovery codes and any pending re-enrollment), passkeys,
  identity-provider links and push devices are removed, and every live API
  key is revoked. Whoever registered first can sign in with their own
  password while the account is unconfirmed, and an admin can raise an
  unconfirmed account's role (`:manage_access`, `:grant_temporary_role`) to one
  that reaches `/editor/settings`, or mint it an API key. So "a self-registered
  viewer cannot enroll a factor" is no defense. The removals run inside the accept's transaction, as
  `SystemActor.new(:account_takeover)` (each action admits that actor and no
  person; the passkey and push-device removals sit above the platform-admin
  bypass), with reads that fail closed, so any error rolls the whole accept
  back rather than handing over an account a stranger can still get into. The
  TOTP columns are cleared from the row re-read `FOR NO KEY UPDATE` in the
  transaction, not from the caller's possibly stale struct. Each removal is
  logged with no person: `second_factor_removed` and `passkey_removed` with
  `via` `invitation`, and `api_key_revoked`. A credential write the
  stranger's session already had in flight cannot slip past the takeover. The
  takeover holds the account's row (`FOR NO KEY UPDATE`) while it forgets the
  account's credentials. A passkey registration, push subscription,
  two-step confirmation, recovery-code regeneration or password change
  (`Passkey` `:register`, `PushSubscription` `:subscribe`, `User`
  `:confirm_totp`, `:regenerate_totp_recovery_codes`, `:change_password`)
  that the stranger's session had in flight takes the account's row first
  (`Changes.GuardAccountTakeover`, through `AccountLock.credentials/2`:
  `FOR SHARE` for the two inserts, `FOR NO KEY UPDATE` for the three user
  updates). If it gets there before the takeover, it commits first, and the
  takeover removes or overwrites what it wrote. If it gets there after, it
  waits, finds the password changed (or the staged secret cleared), and is
  refused with `Errors.AccountTakenOver`. The stranger's sessions are evicted
  once the takeover commits. `:setup_totp` and `:disable_totp` are left
  unguarded on purpose: a secret staged from a stale session is enforced by
  nothing until `:confirm_totp` promotes it, which the guard refuses, and the
  invitee's own enrollment stages a fresh one over it; a stale disable can
  only clear columns the takeover already cleared. Only a confirmed account accepts
  with one click, and it keeps its password and every credential. An erased
  account cannot accept.
- **The other ways the mailbox's owner reaches an unconfirmed account
  (#2594).** Every route that proves the mailbox either proves the password
  too, or takes the account over as the invitation does. The *confirmation
  link* (`User.:confirm_new_user`, declared in Kiln rather than generated)
  asks for the password chosen at sign-up as well as the emailed token:
  whoever gives both is the registrant, and the account keeps everything.
  Whoever cannot is pointed to a reset; a wrong password returns to the page
  without spending the token, which tells only the holder of a valid link
  that the password was wrong. `GuardAccountTakeover` refuses a confirmation
  whose checked password is no longer the row's. A *password reset* finished
  on an unconfirmed account (`:reset_password_with_token`) runs
  `ForgetPriorCredentials` with `unconfirmed_only?`, decided on the row
  locked in the reset's transaction, so a reset of a **confirmed** account
  keeps its factors and is no way past two-step verification. A *magic-link
  sign-in* to an unconfirmed account (`:sign_in_with_magic_link`, declared in
  Kiln so `Preparations.ClaimUnconfirmedAccount` runs before the library's
  `SignInPreparation`) takes the account over through the system-only
  `:take_over_by_magic_link`: confirmed, password replaced with a random hash
  (the owner sets one by reset), display name cleared, every token but the
  link revoked, every other credential forgotten, sessions evicted. It runs
  before the session is minted, so that session survives the sweep and is
  not held at a code prompt only the stranger could answer. An account
  confirmed by the time its row is locked (`Errors.AlreadyConfirmed`) signs in
  untouched; any other failure fails the sign-in. All three paths share the
  `:account_takeover` grant and record `via` `password_reset` or
  `magic_link`.
- **Who can send, and for how long it counts.** A standing platform admin can
  invite or resend at any tier (`StandingAdminOnly`: a temporary admin's
  invitation would outlast the grant). Since #2451 a **standing site admin**
  can too, on their own site only (`Checks.SiteAdminOfInvitationOrg`, from
  **Registrations**): at `:editor` or `:viewer` with no custom role, and only
  with that site as the request's tenant. A live temporary grant to site admin
  does not count, and a standing site admin who is a temporary platform admin
  is refused by `StandingAdminOnly` (failing closed). Resend and revoke are
  capped the same way on both the row and the new values, so a site admin
  can't touch an admin-tier or custom-role invitation, or resend one up to
  either; they may resend or revoke any other invitation on their site,
  whoever sent it. The row's cap is asked again of the stored row, locked in
  the transaction (`Changes.LockInvitationWithinCap`), so a struct loaded
  before a platform admin re-invited the address at `:admin` does not carry
  the site admin past it. A resend makes its actor the sender
  (`invited_by` is re-stamped): once a site admin resends a platform admin's
  invitation, it no longer raises a member an admin has decided about and the operator's
  provider no longer admits on it. An `:admin` invitation is honored at accept time only while
  its sender is still a standing platform admin, not erased and not deleted.
  A `:viewer` or `:editor` invitation is honored whatever has happened to its
  sender since: a removed site admin's pending invitations stay (at most
  `:editor`, 7 days, listed with the sender) until revoked or expired, as a
  platform admin's do. But only one a standing platform admin sent can raise
  an existing membership, apart from an untouched self-registration (below).
- **A site admin's invite reveals nothing about accounts (#2451).** For anyone
  the platform-admin bypass does not admit, `Invitation.:add_or_invite` goes
  straight to the invitation (`Invitations.AddOrInvite`): no account or
  membership is read, nothing is added, no registration approved, and the
  answer is `:invited`, `:reinvited` or `:already_invited` (a row the same
  page lists) whatever the address holds. A suppressed address, or one the
  sites together have sent too many invitations (the cross-site total
  below), is refused to them as `:undeliverable`, not `:suppressed` or
  `:mail_budget` (`Changes.SendInvitation`): the instance-wide list records
  other tenants' bounces and complaints, and the total counts other tenants'
  invitations. A spent share of their own site is theirs to know and is
  refused as `:mail_budget`. Accepting their invitation as an existing account
  is the one-click accept every invitee gets.
- **An invitation raises, never lowers, and a later decision retires it
  (#2452).** Accepting over an active membership below the invited tier raises
  it (`OrgMembership.:raise_role_by_invitation`, admitted only for the
  `:invitations` system actor and a platform admin), but only when the
  invitation's sender is still a standing platform admin
  (`Invitations.sent_by_platform_admin?/1`, #2451), or the row is still an
  untouched self-registration (`self_registered`,
  [ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)).
  Otherwise a site admin's invitation,
  or one whose sender's account is gone, leaves the member's tier as it is and
  reports `:already_member`, so a site admin can't undo a platform admin's
  demotion with a link (membership tiers stay a platform admin's), and a
  deleted sender fails closed. The exception grants a site admin nothing new:
  without the sign-up, the same invitation would have created the membership at
  that tier, still capped at `:editor`. Any admin edit of the tier, custom role,
  scopes or field grants, a temporary tier or an earlier raise ends it, and the
  action checks it on the locked row. Residual: during a rolling deploy, an
  edit made on an older node doesn't end it. The comparison is made on
  the membership row locked `FOR UPDATE`, against its standing tier, so a site
  admin's edit between the page load and the click is what is judged; an equal
  or higher tier is refused before any write and the invitation is simply
  used up. The other grant axes are kept, and the invitee's sessions are
  evicted after the commit. The rule also holds for an account with **no
  membership** and a legacy `User.role` of `:editor` or `:admin` accepting a
  lower-tier invitation to the default site (#2574): the legacy tier is carried
  into a default-site membership first (`Invitations.carry_legacy_tier/5`,
  audited as `:role_granted` with `via: "legacy_carry"` when the carry inserts
  the row; an upsert that meets a membership already there records nothing,
  #3921), judged on the user row
  re-read under `AccountLock.share/1`, and the accept reports `:already_member`
  rather than joining at the lower tier. Only the standing role is protected, so
  a live temporary grant never makes an invitation a carry. An admin's explicit
  Add (`AddOrInvite`) follows the same rule (#3178): it carries
  through the same `Invitations.carry_and_relist/5`, inside a transaction of
  its own, and a pick below the standing legacy tier reports
  `:kept_legacy_tier` with the carried row instead of writing the pick (the
  admin lowers it with an explicit Edit afterwards). Approving a registration
  cannot demote one either (#3179, ruled out by test): `:queue_registration`
  runs for an account the same transaction creates (a password sign-up's
  `Changes.QueueRegistration`, or `SiteSso.Admission` provisioning an unknown
  address), and for an existing one `SiteSso.Admission` admits with no row on
  the site, always at `:viewer`. An existing legacy account above viewer is
  carried by the default site's provider onto a membership at its standing
  tier, never queued, judged on the account as re-read under its lock, and
  refused `:access_elsewhere` by any other site's. A custom role on a swallowed
  invitation or a kept add is not applied, and is reported (#3180): applying it
  could narrow a member an invitation must not lower. `Invitations.honour/4`
  returns `custom_role_dropped?`, the accept page says so without naming the
  role, and `invitation_accepted` carries `custom_role: "not_applied"` in the
  invited site's log. The inviter gets no notice: an administrator who meant to
  restrict someone with an invitation has to read the log or the Team page.
  Because accepting can now raise, a pending
  invitation would otherwise outlive a demotion: `OrgMembership` `:update`
  (when it changes `role` or `role_id`) and `:destroy` delete the pending
  invitation for the member's address on the membership's own site
  (`Changes.RetirePendingInvitation`, through the system-only
  `Invitation.:retire`), locking it before the membership row, the same order
  as the accept, so an edit and an accept racing on one person serialize. The
  retirement is logged as `invitation_revoked`, with the admin who made the
  membership change as the actor, so an invitation never vanishes untraced.
- **Mail as a weapon.** The admin names any address. Invitation mail is budgeted
  per sender (`mail:invitation_sender`, 30 per hour per person, every
  inviter, since site admins can invite, #2451) and per address, split by who
  sends (`AccountThrottle.allow_site_invitation?/2`), so no tenant's sends
  spend another tenant's budget or the operator's:
  - a platform admin spends the operator's share (`mail:invitation`, the
    shared mail budget, 5 per hour by default), which no site's sends touch;
  - anyone else spends their site's share (`mail:invitation:site`, keyed on
    the site and the address, `invitation_site_mail_budget`, 5 per hour by
    default) and then a total across all sites (`mail:invitation:tenants`,
    keyed on the address, `invitation_tenant_ceiling`, 20 per hour by
    default). The total is charged only once the share admits the send, so
    refused attempts never fill it, and a send the total refuses is handed
    back to the share.
  - Both site budgets key on the mailbox (`KilnCMS.Mail.canonical_mailbox/1`:
    case, a `+tag` and the domain's trailing dot folded), the same form the
    newsletter confirmation budget uses.
  - Each site's **first** invitation to an address in a window goes even
    when the total is reached, and is counted. So one address receives at
    most 5 + 20 invitations an hour, plus one for each site that sends after
    the total is reached; the windows are fixed, so up to twice that across a
    window boundary. Sites are created only by platform admins.
  - Residual: several sites' admins together (or one person who administers
    several sites) can keep the total reached, and every other site then
    gets only its first invitation to that address per hour; the refusal
    reads `:undeliverable` to them. The operator's share is not affected, and
    the refusal is logged with the site and the bucket.

  A spent budget or a suppressed address is refused, so the admin is not
  told "sent" for mail that will not arrive. A send that passes the budgets
  is charged even if the write then fails (a pending invitation, the
  invitation cap). The "you were
  added" notice to a confirmed account has its own budget
  (`mail:membership_notice`) and is dropped silently when spent. The mail
  carries no free text from the inviter (that would be a phishing channel from
  this instance's address), and the site and inviter names are HTML-escaped.
  The per-address budgets key on the mailbox (`KilnCMS.Mail.canonical_mailbox/1`),
  as the newsletter confirmation and the form autoresponder budgets do: case,
  `+tag`, a trailing dot and, on `gmail.com` and `googlemail.com`, dots in the
  local part are folded, for the budget key only; the invitation stores the
  address as it was typed.
- **Submit flooding.** Both password accepts and the one-click accept charge the
  per-client registration budget (`ThrottleRegistration`, the `:register`
  bucket), because they arrive over `/live`, past every router plug.
- **The right host.** The link is built on the invited site's host for the
  invited tier (`ConsoleHost.tier_url/3`: the public site host for a viewer,
  the console host for an editor or admin when `KILN_CONSOLE_HOST` is set). The
  page redirects to it if opened elsewhere, so the account and the first
  sign-in happen on the site it was made for.
- **Invite-only sites.** Accepting deliberately skips the `:registration_enabled`
  check: on an invite-only site this is how accounts arrive. The admin's
  choice to invite is the control.
- **Accepting through single sign-on (#2450).** An address with **no
  account** and a live invitation is admitted by single sign-on, and the
  invitation is honoured (`Invitations.honour/4`, `via` `sso` on
  `invitation_accepted`).
  - *The proof is the provider-verified address*, in place of the mailed
    token: the identity provider asserts the address and `email_verified`,
    as for every SSO sign-in. A site's own provider must also vouch for a
    domain the site verified by DNS and whose record is still published
    (`SiteSso.Admission`, rules 1 and 2), so a site admin's provider can only
    speak for that site's own domains.
  - *Site SSO honours the site's own invitation, from any sender*
    (`SiteSso.Admission`, rule 5): the (site, address) invitation, in either
    registration mode, at the invited tier and not queued by
    `approval_for_site_sso` (the invitation is the admin's decision). An
    `:admin` invitation needs its sender to still be a standing platform
    admin. The new account holds that site's membership and nothing else, so
    rule 3 (no access elsewhere) holds.
  - *The operator's SSO honours only invitations a standing platform admin
    sent* (`Changes.RegisterWithSso`, `Invitations.sent_by_platform_admin?/1`),
    and only under invite-only. That provider signs in to the whole
    deployment, not to the site that invited: a site admin's invitation must
    not silently enrol someone in that site through a sign-in made for
    another, so it needs its link or that site's own provider. Under open
    registration nothing is honoured there, and the link still works.
  - *Single use.* The invitations are re-read `FOR UPDATE` inside the
    transaction that creates the account, with each sender checked again,
    and consumed in it; the account, the memberships and the consumption
    commit together or not at all. An invitation gone by then (revoked, or
    accepted by its link meanwhile) leaves site SSO judging the address as
    uninvited, and makes the operator's SSO refuse it with nothing created.
  - *Expired or revoked invitations admit nobody*: the read
    (`Invitation.:live_for_address`, system-only) returns only rows not past
    `expires_at`, and a revoked one is gone.
  - *Identical refusals.* An uninvited address, an expired or revoked
    invitation, another site's invitation (site SSO), an `:admin` invitation
    whose sender was demoted, and a site admin's invitation on the operator's
    SSO are refused exactly as an uninvited address is, so nothing can be
    learnt about who is invited (`site_sso_invitation_test.exs`,
    `sso_invitation_test.exs`).
  - *Existing accounts are unchanged*, an unconfirmed one taken over by the
    operator's SSO included: it signs in as before and its invitation stays
    live for the link (an unconfirmed account's takeover does not also
    honour an invitation).
- **Residuals.** (1) *The token is in the request path.* The request log line
  shows it as `[FILTERED]` (`GET /auth/invite/[FILTERED]`), and the missed-path
  list never records a path that carries it (#2449), as for `/magic_link/…` and
  `/password-reset/…`. `invite_token` is also in `:filter_parameters`.
  (2) *The plaintext link sits in the mail job's args* in `oban_jobs`, and so
  in any backup taken meanwhile, until Oban's Pruner deletes the finished job 7
  days later, as for reset and magic-link mail. (3) *Whoever holds the mail
  holds the invitation.* A forwarded or intercepted link is accepted by
  whoever opens it first; the account it creates has the invited address,
  and an admin can remove the membership from Team. (4) *Accepting through
  single sign-on covers new accounts only* (#2450, above): an invitee who
  already has an account accepts with the link, and a site admin's
  invitation is not honoured by the operator's provider. (5) *Pending invitations from before #2452.*
  A tier change or removal made on a build that had invitations but not #2452
  did not retire the member's pending invitation, so for up to 7 days after
  upgrading such a link raises a demoted member back (and, as before, re-adds
  a removed one). Admins check **Pending invitations** on Team. (6) *A
  genuine registrant who signs in by magic link before confirming loses the
  password they chose* (#2594): the link cannot tell them from the address's
  owner, so the takeover replaces it, and they set a new one by reset. The
  confirmation link, which asks for the password, is the way to keep it. A
  holder of a valid confirmation link can guess the sign-up password on that
  page without a throttle; holding the link already lets them reset it. (7) *What the takeover does not touch:* memberships on
  other sites, billing, and newsletter subscriptions stay as the first
  registrant left them. Erasure clears the TOTP columns too
  (#2594).

### Account unlock (#2250)

`AccountThrottle` pauses password sign-in for an address after 20 attempts in
15 minutes, and the pause answers exactly as a wrong password does. An emailed
link lets the owner lift it without waiting or resetting the password
(`KilnCMS.Accounts.SignInUnlock`; the reasoning is
[ADR 0023](decisions/0023-an-unlock-link-lifts-only-the-account-pause-and-the-pause-stays-undisclosed.md)).
The how-to is
[Lift a sign-in pause by email](account-administration.md#lift-a-sign-in-pause-by-email).

- **No stronger than a reset.** The link goes only to the account's mailbox,
  and whoever reads that mailbox can already reset the password, which lifts
  the pause too. The link does less: it clears the `signin` counter for the
  account's current address (`AccountThrottle.unlock/1`) and nothing else. Not
  `challenge:free_signin`, the `2fa` budget, the alert windows, `ip:auth` or
  the challenge gate's IP axes. It signs no one in, mints no session, confirms
  nothing and touches no other token.
- **The pause stays undisclosed to the public.** The sign-in page shows the
  same link to everyone, the request page answers one sentence for every
  address, `POST /api/auth/recovery` answers `202` for every address (#2511),
  and `POST /api/auth/sign_in` still answers a paused account with the
  generic `401`. There is no JSON redeem endpoint. The one place a pause
  shows is the **Sign-in paused** badge on an account's page in
  `/editor/accounts`, which only platform admins can open (#2511).
- **The request does the same work for every address.** `request/2` hands
  the address to a task under its own `Task.Supervisor` (at most 20 children,
  apart from the shared `KilnCMS.TaskSupervisor`) and returns. The task mails
  only a confirmed, not erased, not demo-shared account that is paused right
  now and is a member of the requesting site, and only then charges the
  per-address budget (`mail:sign_in_unlock`, 3 an hour), so a name that is
  never mailed writes no counter row. The mail echoes nothing from the request
  (no IP, no attempt count), so it cannot carry a phisher's text.
- **The token.** An AshAuthentication JWT, purpose and `act`
  `sign_in_unlock`, 15 minutes, stored like every token. A redeem lifts the
  pause first and then spends the token through the token resource's atomic
  revoke (#2511; two concurrent redeems both lift, which is idempotent, and
  exactly one wins the revoke). A lift the counter store could not take
  (`AccountThrottle.unlock/1` answering `{:error, :unavailable}`, from
  `ThrottleStore.clear/2`) leaves the token unspent and is refused as
  `unavailable`, so a store fault no longer leaves a spent link and a paused
  account behind a success page. A revoke that fails for any reason other
  than a concurrent redeem is logged and reported as a success, since the
  lift happened; the token then stays usable until it expires. It is revoked
  with every other token on a password change or reset. It
  is refused as a bearer credential and by the reset, confirmation,
  magic-link and token sign-in routes. Its claims, also stored in
  `tokens.extra_data`, bind it to the requesting site (`org`: refused
  elsewhere, and not spent there) and to the address it was mailed to (`ed`, an
  HMAC keyed from `secret_key_base`, so the stored value is not a lookup away
  from the address).
- **Opening is not redeeming.** The `GET` renders the same page for any token
  and spends nothing, so a scanner that follows the link does not use it.
  Only the CSRF-checked `POST` redeems.
- **Who calls it.** `User` `:request_sign_in_unlock` and
  `:redeem_sign_in_unlock` are `forbid_if always()`, and
  `SignInUnlockAction` refuses an actor-carrying call because the admin bypass
  would pass that ([policy-matrix.md](policy-matrix.md)). No signed-in person,
  an operator included, can mint or spend a link. The request is reached from
  `/sign-in/unlock` and from `POST /api/auth/recovery`
  (`KilnCMS.Accounts.RecoveryRequest`), both with `authorize?: false` and the
  request host's site in the context.
- **The console lift (#2511).** `User` `:lift_sign_in_pause` calls the same
  `AccountThrottle.unlock/1` for a named account, without a link. The policy
  admits platform admins; `KilnCMS.Accounts.AdminSignInUnlock` also refuses a
  temporary one (a grantee could otherwise take the per-account guessing
  bound off any account, an admin's included), an erased account, and an
  account that is not a member of the site in the action context, so the
  `sign_in_pause_lifted` event always lands in the log of a site the account
  belongs to. It is refused while the console shares an origin (ADR 0093).
- **Audit.** `sign_in_unlock_requested` only once a mail is queued
  (`surface` `browser` or `api`), `sign_in_unlocked`, `sign_in_pause_lifted`
  (the console lift: the admin as actor, the account as target), and
  `sign_in_unlock_refused` (sampled per IP like a
  failed sign-in, with the account named only when the link's signature
  verified and the account belongs to the site). See
  [security-events.md](security-events.md).
- **Residuals.**
  (1) *A link holder gets 20 more attempts.* Whoever holds a link (the
  owner, or someone reading the owner's mail) can redeem it for a fresh
  sign-in budget: 20 more password attempts per link, at most 3 links an
  hour per address. Each attempt still pays the human-verification check
  where the operator turned it on (the free attempts are not given back), the
  per-IP limits and the second factor. Someone reading the mailbox could
  reset the password instead, so this is not a new capability, but it is a
  quieter one: the attacker keeps guessing without changing the password,
  which the owner would notice.
  (2) *Denial of the unlock mail.* An attacker who knows the address can
  keep the account paused by guessing, and can spend its 3 unlock mails an
  hour by asking for them; the owner then gets no link until the hour rolls
  (they receive the 3 the attacker caused). A password reset, which has its
  own mail budget, and waiting are still open, and an attacker still guessing
  re-pauses the account within seconds of any unlock anyway.
  (3) *The node-local fallback.* An unlock is a `clear` of the shared
  Postgres counter, so it reaches every node (`ThrottleStorePeerTest`), and
  it is reported as failed when the shared store does not take it (#2511). A node
  that counted attempts in its own ETS fallback while the database was
  unreachable keeps those counts through an unlock made elsewhere, until its
  window rolls. That is `ThrottleStore`'s documented bound, not a new one.
  (4) *The token is in the request path*, as for invitations, reset and
  magic links. The request log line shows it as `[FILTERED]`, and the
  missed-path list never records a path that carries it (#2449);
  `unlock_token` is also in `:filter_parameters`. (5) *The plaintext link sits in the mail job's
  args* in `oban_jobs` until Oban's Pruner deletes the finished job 7 days
  later; it has expired long before. (6) *A newer link does not revoke an
  older one*; each is short-lived and single use, and the mail budget bounds
  how many exist. (7) *A scanner that submits forms* (not just follows
  links) can spend a link; the refusal page says so and offers a new one.
  (8) *A link revoked by a password change is logged as `used`*, not as
  revoked.

### Registration approval (#2251)

A site can make password sign-ups wait for an admin
(`KilnCMS.CMS.SiteRegistration`, `KilnCMS.Accounts.Registrations`; the
reasoning is
[ADR 0024](decisions/0024-a-registration-awaiting-approval-is-a-membership-that-grants-nothing.md)).
The how-to is
[Approving registrations](account-administration.md#approving-registrations).

- **One choke point.** Waiting is a `status` on the account's
  `OrgMembership`, and `KilnCMS.Accounts.Scoping` grants nothing through a row
  that is not `:active`: no tier, no audiences, a denied type scope, no field
  grants. Every surface already asks `Scoping`, so none needed its own check.
  The row still makes the account affiliated, so it is `:none` on every other
  site, the default one included.
- **Site admins see applicants' addresses, and only those.** Until now a site
  admin who is not a platform admin could not read another account (`User`
  reads are self-only). The queue shows each applicant's email address, name
  and whether it is confirmed. `Registrations.page/2` reads those columns as
  the system, for the user ids of rows that the `:registration_queue` read
  returned, and that read admits only an admin of the org the
  `organization_id` argument names (`Checks.AdminOfMembershipOrg`), never the
  request's host. So a site admin sees exactly the people who asked to join
  their site, and an admin of site B is refused site A's queue from any host.
  The `User` policies are unchanged.
- **Hijack by an unconfirmed address.** Anyone can register an address they
  don't own. Approving it would give the site's access to whoever typed it, and
  the real owner, signing up later, would find the address taken. So approving
  requires `confirmed_at`, checked on the locked row inside the action
  (`Changes.DecideRegistration`), not just hidden in the page. Rejecting does
  not require it.
- **Bot waves.** A flood of sign-ups costs an admin nothing to ignore: the
  queue lists confirmed, unconfirmed and rejected applicants separately, 50 a
  page on a keyset, with counts capped at 100, so an unconfirmed wave neither
  loads unbounded nor pushes approvable applicants off the first page.
  Registration's own per-address throttle and human verification apply first.
  A site that erases unconfirmed applicants it rejects (#2514, below) also
  removes the wave's accounts as it rejects them, rather than keeping a pile
  of accounts for addresses nobody proved they own.
  A standing admin can reject a wave in bulk (#2515), and a site can have
  unconfirmed rows turned away daily after a number of days it sets (below).
- **Notifying admins can't be turned into a mail flood.** Admins are told
  only when an applicant confirms an address (a link mailed to it, a password
  reset, or accepting an invitation), not on sign-up, so an unconfirmed wave
  sends no notice at all. The `:registration_pending` notice collapses: one
  unread row per admin and site, and the email goes only when a new row is
  written (`Notifications.record_in_app_result/1`). A confirmed wave is one
  notice and one email per admin until that admin opens the queue.
- **A resent confirmation can't be turned into a mail flood (#2607).** An
  applicant signed in to an unconfirmed account can ask `/account` for a new
  confirmation link (`KilnCMS.Accounts.ConfirmationResend`). Anyone can
  register an account for an address they don't own, so the mail may go to a
  stranger, and the person asking is the registrant, not the address's owner.
  Three bounds apply. It needs a session on the account, so one registrant
  reaches one address and there is no anonymous form to point at a list. It is
  charged `AccountThrottle.allow_mail?(:confirmation_resend, email)`, 3 per
  address per hour, atomically and in the domain function rather than the
  LiveView, so a replayed socket event pays it too; refusals are logged. It
  re-reads the account and its registrations first and sends nothing, and
  charges nothing, to an account confirmed, erased, held after a restore, or
  no longer waiting on a `:pending` registration. The link confirms nothing on
  a click: it asks for the sign-up password (#2594), which the owner does not
  have, and the budget is separate from the address's password-reset budget,
  so the owner's way in, a reset that takes the account over, is never spent
  by these. Residual: until the registration is decided or the account is
  taken over, its registrant can keep the owner receiving 3 of these an hour,
  each saying "If you didn't create this account, you can ignore this email."
  Earlier links are not revoked by a new one. The registration and OIDC
  identity-link confirmations go through the add-on and are not charged
  against this budget.
- **No applicant data in the bell or the admin email.** The notice's title is
  the site's name, with no excerpt and no actor; the email names the site and
  links to the queue. An applicant's address and name stay in the queue,
  behind its admin-only read, and do not end up in an inbox or a mail
  provider's logs. Recipients are standing admins only
  (`Notifications.Registrations.recipient?/2`): a temporary platform admin,
  which may not decide, and an erased account are left out.
- **Decision emails can't be aimed at strangers.** Rejecting is allowed
  before confirmation, so the rejection is mailed only to a confirmed address
  (`Changes.MailRegistrationDecision`): registering someone else's address
  and getting it rejected does not make the site mail them. Approval already
  requires confirmation. An erased account is mailed nothing, and approving
  one is refused (`:erased`).
- **Decision emails carry nothing an admin typed.** Approval is one sentence
  and a sign-in link on the site's host; rejection is one neutral sentence
  with no reason, no link and no name of who decided. There is no free-text
  field, so the feature can't be used to send arbitrary content from the
  site's address. Both, and the admin email, are sent for the site
  (`org_id:`), so they leave through the site's own SMTP relay when it has one
  (#1322), and the site's suppression list applies.
- **Best effort, after commit.** Notices and mails run through
  `KilnCMS.AfterCommit` once the confirmation or decision has committed; a
  failure is logged and cannot roll it back or block it.
- **Billing.** The entitlement recompute gives a paying reader a viewer
  membership on a site where it has none, which would let anyone pay past the
  queue. On a site that requires approval, `Billing.Membership` `:start` is
  refused (`Validations.RegistrationApproved`) unless the account is already
  let in there (`Scoping.effective_tier/2` is not `:none`, which includes the
  legacy membership-less viewer on the default site), and the recompute
  creates no viewer row for an account that is not. A waiting or rejected row
  on the site is always refused, the one a last removal leaves included. Residual: on a site that does **not** require
  approval, an account waiting on another site can still pay and becomes a
  viewer member of that site; that site chose open sign-up.
- **Each site decides for itself
  ([ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)).**
  A password sign-up gets a row on the site it was made on: `:pending` there,
  or an active `:viewer` one if that site needs no approval. Either way it is
  affiliated and holds nothing on the default site, so an open site B is not a
  way past the default site's queue. **Accepted:** the default site's
  setting no longer covers sign-ups on other sites, so an operator who relied
  on that must turn approval on for each.
- **Removing someone is not a way in.** An account with no membership is a
  viewer on the default site, so removing a last membership would let the person
  in there without review. When the default site requires approval, or its
  setting can't be read, the removal leaves a `:rejected` row on the site it
  was made on (`OrgMembership.:keep_removed`), in the same transaction: they
  hold nothing anywhere until an admin of that site approves them or a newer
  invitation lets them in. Platform admins and erased accounts get no such row.
  On a default site that needs no approval nothing is kept, and they are the
  viewer anyone could become there.
- **Fails closed.** The setting is read before the sign-up's transaction as
  a system actor admitted to `read` only, `authorize_with: :error`. An
  unreadable row refuses the sign-up and creates nothing, and an unreadable
  setting at checkout refuses the start; "no approval needed" is the
  direction that would let an unreviewed account in.
- **Decisions race safely.** Approve and reject lock the row
  (`get_and_lock_for_update`) and refuse one that is no longer waiting, so two
  admins or a stale tab cannot both decide. Sessions are evicted after commit,
  so the reconnect is authorized against the decided row. A temporary platform
  admin is refused by `StandingAdminOnly`.
- **Who may queue.** `OrgMembership` `:queue_registration` admits only the
  `:registrations` system actor (the password sign-up and the site single
  sign-on admission); the platform-admin bypass forbids it, so no person can
  create a waiting row, for themselves or anyone. `:register_member` and
  `:keep_removed` are closed the same way.
- **Mixed-version nodes.** A node on the previous release has no `status` and
  reads a waiting (or rejected) row as an active viewer membership: no
  audiences, but comments and checkout where viewers may. Operators turn
  approval on only once every node runs the new release, and before rolling
  back anonymize the waiting and rejected accounts they would not let in
  ([ADR 0024](decisions/0024-a-registration-awaiting-approval-is-a-membership-that-grants-nothing.md#upgrade-notes)).
- **Invitations decide registrations, without reopening a rejection by
  accident (#2514).** An invitation is a platform admin's decision to let an
  address in, so accepting one approves the invitee's waiting or rejected
  row on that site with the invited tier
  (`OrgMembership.:approve_registration_by_invitation`, admitted only for the
  `:invitations` system actor and a standing platform admin). A rejected row
  is approved only if the invitation was sent or last resent **after** the
  rejection (`invited_at` later than `decided_at`, compared on the locked
  row; equal or missing times leave the rejection standing). An invitation
  older than the rejection is refused as "no longer valid", with the same
  page as any other dead link, and the accept rolls back, confirming
  nothing. So a site admin's rejection is not undone by an invitation that
  predates it. A platform admin's direct add on Team overrides any rejection,
  because it is a decision made now, and does it visibly: the outcome is
  `:approved_over_rejection`, the page says the rejection was overridden, and
  the log records `registration_approved` with `via` `added` and that admin
  as the person. Approval still requires a confirmed, unerased applicant: an
  unconfirmed address is invited, never added, and the invitee proves the
  address by accepting. The applicant's sessions are evicted after the
  accept's own commit (`KilnCMS.AfterCommit`), not when the nested approval
  finishes, so a reconnect is never authorized against the row before it is
  committed, and a rolled-back accept evicts nothing.
- **A site's own single sign-on can be held for approval (#2514).**
  `SiteRegistration.approval_for_site_sso`, off by default and independent of
  `approval_required`, gives an account the site's provider brings in, a
  **new** one or an existing one with no row there, a `:pending` row (`queue_registration`, `method: site_sso`)
  instead of a `:viewer` membership. The account gets a session that grants
  nothing. Rule 3 of `SiteSso.Admission` (no access on any other site) still
  holds: the pending row is on this site only, so the
  account stays affiliated and is never the legacy membership-less viewer on
  the default site. A pending or rejected row on *another* site refuses the
  sign-in only when it carries something an approval would grant (a tier above
  viewer, audiences, a custom role, scopes or field grants); a bare one is no
  access. The
  setting is read only when a row would be written, before the
  transaction, and fails closed: an unreadable row refuses the sign-in
  (`:registration_settings_unavailable`) and creates nothing.
- **Erasing a rejected account is a site's opt-in, limited to unconfirmed
  applicants (#2514).** `SiteRegistration.rejected_accounts` is `:keep` by
  default; with `:erase_unconfirmed`, rejecting an applicant whose address was
  never confirmed erases the account (`User.:anonymize`) in the rejection's
  transaction (`Changes.EraseRejectedAccount`). A confirmed rejection is always
  kept: the kept account holds the address, which is what stops the same
  person registering on the site again, and erasing it would hand them a fresh
  start. An unconfirmed sign-up proves nothing about who owns the address, so
  erasing it gives up little, and it frees an address a stranger may have
  registered in its owner's name. Nobody is mailed, since an unconfirmed
  applicant never is. An unreadable setting means keep: erasure cannot be
  undone, so it needs the site's known consent.
- **Only an account that is nothing but its application can be erased.** A
  site admin may not erase accounts, and this does not let them: the account
  must have been created by this registration (`created_account`), be
  unconfirmed, unerased, a standing *Viewer* with no live grant and no
  audiences, with no other membership of any status on any site, and nothing
  may reference it (paid membership, API key, content, version, comment, task,
  media, release, invitation sent, consent, newsletter row or logged event:
  `Accounts.Registrations.Erasure`, one query). The referencing tables are a
  static list, and a test holds every foreign key to `users` to it, so a new
  table cannot silently stop blocking. Anything else keeps the account. So a
  site admin can erase only an account that exists solely because someone
  applied to *their* site and has done nothing since.
- **Who may erase.** A **standing** admin of the site, or a standing platform
  admin (`Erasure.standing_admin?/2`), and only when the console's dialog
  said the account would be erased (`erase: true`; a client pushing the
  argument without it is still bound by the setting and the check). A
  temporary admin may reject, but the account is kept: an erasure would
  outlast the grant that allowed it.
- **The system actor's grant is held to one erasure.** The deciding admin may
  be a site admin, who is refused `:anonymize`, so the erasure runs as
  `SystemActor.new(:registrations)`, which the `User` policy now admits to
  `:anonymize`. A policy can only name the subsystem, so
  `Changes.GuardRegistrationErasure` on the action narrows it: the changeset
  context must name a membership of this account on that site that is
  `:rejected`, with `created_account`, and with exactly the `decided_at` this
  transaction wrote; a transaction must be open; the account's row is locked
  `FOR UPDATE`; and the erasable check must pass again. Anything else is
  refused (`ErasureRefused`) before the scrub touches anything. Any other
  caller that ever obtains the `:registrations` actor cannot use it to erase
  an arbitrary account.
- **A row lock, not a check alone, against races.** Under READ COMMITTED the
  erasable check cannot see a membership, key or confirmation that another
  transaction is writing. So the rejection takes the account's `users` row
  `FOR UPDATE` before it locks the membership (only when it will try to
  erase), and every path that would give the account a footprint or confirm
  it takes the same row `FOR KEY SHARE` first (`Accounts.AccountLock`): every
  `OrgMembership` create (resource-wide), both approvals, `Billing.Membership`
  `:start` and `:comp`, the entitlement recompute's write, `ApiKey` `:create`
  and `:rotate`, and the three `User` updates that confirm an account
  (`:confirm_new_user`, `:reset_password_with_token`,
  `:accept_invitation_with_password`). Whichever locks first goes first. An
  erasure that waited checks against what the other committed, a
  confirmation included, and keeps the account. A writer that waited reads
  `anonymized_at` and is refused (`AccountErased`), so no membership, key,
  password or session lands on the tombstone, and the entitlement recompute
  writes nothing to an erased account. Lock order is the users row, then any
  membership row, on every path, so they cannot deadlock. A foreign-key
  insert alone would only make a writer wait and then succeed against the
  tombstone, which is why the listed paths lock and re-read explicitly.
- **One transaction.** A failed erasure rolls the rejection back, so a
  rejection never claims an erasure that did not happen. The security event
  is recorded after the erasure: `registration_rejected` with
  `outcome: erased` and no target (it would name only a tombstone), or
  `outcome: kept` naming the applicant.
- **Erasure itself deletes more (every erasure).** Web Push subscriptions (an
  endpoint that reaches the person's device), private saved views, and the
  notifications addressed to the account are deleted, and stored audiences
  are cleared in their own statement, which a stale copy of the account
  could previously skip ([data flows](data-flows.md#subject-rights-workflows)).
- **Unconfirmed registrations expire without an admin (#2515).**
  `SiteRegistration.expire_unconfirmed_after_days` (`nil`, off, by default;
  1 to 365) has `Registrations.ExpiryWorker` reject, once a day, the waiting
  rows whose applicant is still unconfirmed that many days after
  registering. The automated path is held narrower than an admin's:
  - **A scoped system actor.** It runs as `Registrations.system/0`
    (`SystemActor.resolve(:registration_expiry)`), a label no other code uses,
    which the policies admit to three actions only: `OrgMembership`
    `:registration_queue` (to list one site's waiting rows),
    `:expire_registration` and `:requeue_expired_registration` (below). The
    platform-admin bypass forbids `:expire_registration`, so no person can
    call it, a platform admin included, and its policy admits no other
    subsystem.
  - **Never an erasure, never a mail.** `:expire_registration` has no
    `EraseRejectedAccount` and no `MailRegistrationDecision`: the account is
    kept whatever `rejected_accounts` says, because an erasure takes a
    standing admin who saw a confirmation
    ([ADR 0024](decisions/0024-a-registration-awaiting-approval-is-a-membership-that-grants-nothing.md),
    part three (c2)), and an
    unconfirmed applicant is never mailed anyway.
  - **Re-checked under the account's lock.** `RequireUnconfirmedApplicant`
    runs with `always?: true`, so whatever the context says it takes the
    account's row before the membership's and refuses an applicant who
    confirmed after the worker read the row (`:confirmed`). A confirmation
    racing the run either commits first and is skipped, or waits and lands
    on a rejected row.
  - **Rejects, never deletes.** Deleting the pending row would leave an
    account with no membership at all, which the legacy affiliation reads as
    a viewer on the default site: an expiry would hand a bot the access a
    rejection withholds. A rejected row grants nothing and keeps the address
    from registering on the site again.
  - **Only a standing admin sets it.** The setting decides future
    registrations every day, long after a temporary grant ends, so
    `CMS.Validations.RegistrationExpiryStandingAdmin` refuses a temporary
    site admin or temporary platform admin any change to it (on `:save`,
    `:update` and `:destroy`), as deciding a registration already takes a
    standing admin. If the stored value can't be read to compare, the write
    is refused. Every other actor falls through to the policies.
  - **Bounded.** At most `Registrations.expiry_cap/0` (1,000) rows per site
    per run, one transaction each, and a site whose setting can't be read is
    skipped, never treated as on. Each row records `registration_rejected`
    with no person, `outcome: kept` and `expired: true`.
  - **The re-queue undoes the expiry and nothing else.** A row the expiry
    rejected carries `expired_at` (set with `decided_at`, cleared by an
    approval), and `:requeue_expired_registration` puts back to `:pending`
    only a `:rejected` row with it set, whose applicant is confirmed and not
    erased (`Changes.RequeueExpiredRegistration`, refusing `:not_expired`,
    `:unconfirmed`, `:erased`). An admin's rejection has no `expired_at`, so
    it is never undone here; only an admin approving it does. The checks run
    under `LockAccount` (account row first, `refuse_erased?: false` so the
    change refuses `:erased` itself) and `get_and_lock_for_update()`, on the
    row as locked, so an approval that commits first is seen and the
    re-queue refused. Rows rejected before the upgrade have `expired_at`
    `NULL` and read as an admin's.
  - **Who may re-queue: the applicant's own row, or the system.** The policy
    admits the `:registration_expiry` system actor scoped to this action, or
    an actor whose id is the row's `user_id`. The platform-admin bypass
    forbids the action, so no admin can push another person's row back into a queue;
    an admin approves instead. The `/account` button re-reads the
    applicant's own memberships as the applicant before calling it, so a
    forged or replayed id finds nothing or is refused.
  - **Only the confirmation link re-queues automatically.**
    `Changes.AnnouncePendingRegistration` calls `Registrations.requeue_expired/1`
    on `:confirm_new_user` only: that link asks for the sign-up password, so
    it proves the registrant as well as the mailbox. A password reset, a
    magic-link or single sign-on takeover, or an invitation accepted with a
    password proves only the mailbox, whose holder may not be the person who
    registered, so the row stays rejected until they click **Ask to be
    considered again** on `/account` as a signed-in, confirmed account. An
    invitation is the one exception the other way: it is an admin's decision,
    so `DecideRegistration.superseded_invitation?/2` lets any invitation,
    older or newer, approve over an expiry, while an admin's rejection is
    still overruled only by a newer one.
  - **Best effort, failing closed.** The automatic re-queue runs after the
    confirmation commits, before the admins are told, as the system actor;
    a refused or failed row is logged and stays rejected, and the
    confirmation stands. Each re-queue records `registration_queued` with
    `requeued: true` and no `method`, so it raises no `registration_pending`
    alert of its own; the confirmation's `registration_confirmed` does (the
    button records one too). A wave cannot turn this into a flood: the admins
    hear through the per-site notice, which a wave collapses into one.
  - **Resending the link to an expired-only applicant.** `ConfirmationResend`
    now treats a row the expiry rejected as waiting on the confirmation, so
    such an applicant can get a fresh link; never for a row an admin
    rejected. The usual hourly per-address budget applies.
- **The reject dialog predicts erasure, one bit per row (#2515).** On a site
  that erases unconfirmed rejections, the console asks
  `Erasure.advisory_erasable_ids/2` (one unlocked query for the page's
  unconfirmed rows) whether each account is erasable, so the dialog can say
  "erased" or "kept" before the click. That is a cross-site signal: a site
  admin learns, before rejecting, whether an unconfirmed applicant has
  anything beyond this registration (a membership or content elsewhere),
  never what. Only a boolean reaches the page, never `Erasure.check/1`'s
  reason. It is the same bit the "erased" or "kept" outcome below already
  gives after the click, about an account their own site's registration
  created. The prediction never decides anything: the rejection checks again
  under the account's lock, and a row predicted kept is sent without
  `erase: true`, so it is never erased.
- **Notification links follow live on their own console (#2515).** A
  registration notice or retention notice links to a site's own console
  host (`Notifications.Link.external_url/1`). `Link.destination/2` follows it
  with a live navigation when its scheme, host and port are the console's
  the bell or inbox is read on, and with a full page load otherwise. The
  comparison uses `socket.host_uri`, which the client supplies at join, but
  it only chooses how that client's own click is followed: a forged value
  can at most turn a full page load into a live navigation to the same path
  on the host it is already connected to, where the router, the console host
  checks and the policies apply as for any navigation. A URI that isn't one
  keeps the full page load.
- **Enumeration.** The sign-up page says nothing about waiting, and a
  registration for an existing address answers as before. Single sign-on
  answers a new and an existing account the same way whether or not the new
  one waits: both are signed in. **Add or invite** tells a platform admin,
  after the fact, that a confirmed address had a waiting or rejected
  registration on the site (the outcome names it); for an unconfirmed address
  it says nothing and invites. That is an admin of the site learning about
  its own applicants, and a platform admin can read every account anyway.
  Erasing (#2514) adds one bit: "erased" or "kept" after rejecting an
  unconfirmed applicant tells a site admin whether that account is more than
  its application here (another membership, content, a key) without saying
  what. The account was created by a registration on their site, so the bit
  is about their own applicant, and the event records the same outcome.
- **Residuals.** (1) Closed by
  [#2526](https://github.com/The-Verscienta/kiln_cms/issues/2526): the
  erasable check runs while the account's row is locked `FOR UPDATE`, and
  every column it reads in the core schema now leads an index of its own (no
  `org_id` in front, since the lookup names no site), so each lookup is an
  index probe rather than a scan of every referencing table while the lock
  is held. A test fails CI if a core blocking column is added without one.
  What remains: a project overlay's own content types still have no index on
  `author_id`, so on an overlay those tables are scanned; the check still
  runs twice per erasing rejection (once in the rejection, once in the
  guard); and the indexes are built `CONCURRENTLY` on upgrade, so until that
  migration finishes the old scans apply.
  (2) Closed by #2515: deciding takes a standing admin of the row's site
  (`Checks.AdminOfMembershipOrg` with `standing?: true`), so an admin by a
  temporary membership grant is refused, as `StandingAdminOnly` refuses a
  temporary platform admin, and neither is told about the queue. Both may
  still read it, applicants' addresses included: the read is the effective
  admin's, as every other admin read on the site is. (3) A node on an older
  release cannot load a `registration_pending` notification, so during a
  rolling deploy or after a rollback an affected admin's bell there lists
  nothing ([#2509](https://github.com/The-Verscienta/kiln_cms/issues/2509));
  an availability gap, not an exposure. (4) A magic-link sign-in does not
  confirm an account, so an applicant who only ever signs in that way is
  never announced
  ([#2516](https://github.com/The-Verscienta/kiln_cms/issues/2516)).
  (5) Closed by ADR 0118: an existing account with no membership on the site
  is held like a new one when its provider first admits it
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515)).
  (6) Sending, resending or re-inviting an address whose registration was
  rejected does not tell the platform admin about the rejection; if the
  invitee accepts, the rejection is overridden, and only the
  `registration_approved` event (`via` `invitation`) after the
  `registration_rejected` shows it. (7) A node on an older release ignores
  `approval_for_site_sso` and provisions single sign-on accounts as active
  viewers; operators turn it on only once every node runs the release.
  (8) A node on an older release takes no account lock on its membership,
  billing, key and confirmation writes, so during a rolling deploy an
  erasure can race one of them and attach it to a tombstone, or erase an
  account that has just been confirmed. Operators turn `erase_unconfirmed`
  on only once every node runs the release
  ([ADR 0024](decisions/0024-a-registration-awaiting-approval-is-a-membership-that-grants-nothing.md#upgrade-notes)).

### A site that closed registration

A site admin can close registration for their own site
(`KilnCMS.CMS.SiteRegistration` `registration_closed`, off by default). The
how-to is
[Close registration on a site](account-administration.md#close-registration-on-a-site),
and the reasoning is
[ADR 0122](decisions/0122-a-site-that-closes-registration-also-refuses-to-finish-registrations-in-progress-and-the-site-signed-up-on-decides.md).

- **The action refuses, not the page.** `Changes.RefuseClosedRegistration`
  on `User.:register_with_password` refuses for the registration's tenant
  (the host's site, or the default site when there is none), so the
  LiveView form, the plain POST and a direct call are all refused. Hiding the
  form (`KilnCMSWeb.AuthOverrides.RegistrationClosed`) and redirecting
  `/register` (`KilnCMSWeb.SignInLive`) only stop the page offering what
  cannot work.
- **Refused before anything is spent or looked up.** The change is declared
  right after the per-address throttle, in a `before_transaction` hook.
  Those run in the order they were added and stop at the first error, so on
  a closed site no human-verification token is spent, no password goes to
  the breach lookup or is hashed, and the address is never looked up. A
  known and an unknown address get the same `RegistrationRefused`
  (`:closed`), no row is written and nobody is mailed: closing a site does
  not turn its sign-up form into a way to ask who has an account. A refused
  sign-up runs no bcrypt for either address, so there is no timing
  difference between them either.
- **The site's own single sign-on gives nobody a first membership**
  (`SiteSso.Admission`, rule 6). An unknown address is not provisioned, and
  an existing account with no row on the site is not given one; both are
  refused `:registration_closed`, before any write for the first and under
  the account's lock for the second. The browser is told the site is
  closed and pointed to an invitation link, in one sentence for an address
  with an account and one without; it is reached only after the site's
  provider vouched for the address on a domain the site verified. An
  existing account that holds an invitation is refused too, and accepts by
  the link. An account with a row
  here in any status signs in as before, so closing does not lock members
  out and does not turn a rejected row into anything else.
- **A registration in progress cannot finish.** An account that signed up
  before the site closed and never confirmed its address is refused on the
  three self-service ways it becomes confirmed
  (`Changes.RefuseClosedConfirmation`): `:confirm_new_user`,
  `:reset_password_with_token` on an unconfirmed row, and
  `:take_over_by_magic_link`, whose failure fails the magic-link sign-in.
  Otherwise closing would be undone by anyone who registered a pile of
  addresses the day before. The change attaches nothing to a confirmed row,
  so a confirmed account's reset and magic link are untouched and a reset is
  still never refused for a member.
- **Which site decides: the account's, never the request's.** A confirmation
  link works on any host of the installation, so the host it is opened on
  is something the applicant chooses. The sites consulted are those where the
  account holds a membership its own sign-up wrote and no admin has let in
  since, read as the system: an active row still `self_registered` (ADR
  0118), or a `created_account` row that still waits or was turned away. Any
  one of them closed refuses. A row an admin wrote, approved or changed is
  that admin's decision about the person, so its site's closure does not
  reach them, and an account with memberships but no such row is not
  refused. An account with no memberships at all holds its tier on the
  default site, so the default site's switch decides for it.
- **Only the holder of a valid link learns the site is closed.** The hook
  runs after the action's validations and skips an invalid changeset, so a
  made-up token, and a confirmation with the wrong password, are answered
  as on any site. The refusal is told to whoever holds the token (and, for
  the confirmation link, the password): the applicant, who knows where they
  signed up.
- **The other ways onto the site are closed with it.** A paid membership
  gives no first membership on a closed site: `Billing.Validations.RegistrationApproved`
  refuses the start (`RegistrationRefused`, `:closed`) for an account that
  holds no tier there, and `Billing.Entitlements` creates no membership for
  one, exactly as on a site that requires approval. An account that already
  holds a tier there may pay. `Changes.RequeueExpiredRegistration` refuses
  to put a registration the expiry turned away back on a closed site's
  waiting list. `Accounts.ConfirmationResend.request/2` answers `{:error,
  :closed}` and mails nothing, so the site's closure is not a reason to
  keep mailing an address nobody proved they own.
- **Two doors are left open on purpose.**
  - *An invitation.* `:register_with_invitation` and
    `:accept_invitation_with_password` do not check the switch, and
    `SiteSso.Admission` still provisions an invited address (rule 5). An
    invitation is an admin's decision about one address, and it is how
    accounts arrive on a closed site, as on an invite-only deployment.
    Accepting one over an unconfirmed account confirms it by taking it over.
  - *The operator's provider.* `:register_with_sso` and `:take_over_by_sso`
    do not check it either. That provider signs in to the whole
    installation, not to a site, so no site admin can close it; an account
    it creates holds no membership on the closed site. It can still confirm,
    by takeover, an unconfirmed account that signed up there.
- **It only narrows.** The deployment's `:registration_enabled` is still
  validated on `:register_with_password`, and the site's switch can refuse
  where the deployment allows, never the reverse.
- **Fail-closed.** `RegistrationPolicy.settings/1` and `closed/1` answer
  `{:error, :unavailable}` for an unreadable row, and every caller that
  refuses on closed refuses on that: the sign-up and the confirmation with
  `RegistrationRefused` `:settings_unavailable`, the provider with
  `:registration_settings_unavailable`; the paid-membership start and the
  re-queue likewise. So does an unreadable membership
  list on a confirmation. Nothing is created and a confirmation token is
  not spent, so the refusal is retryable. Two readers do not refuse: the
  sign-in page hides the form only on a read that said closed, and the
  action behind the form still refuses; and the confirmation resend sends on
  an unreadable setting, leaving the confirmation itself to decide.
- **Who can close.** Saving the row is the site admin's `OrgSettings` write
  (a temporary admin included), recorded as `org_setting_changed` with
  `setting` `site_registration`. Closing is reversible by the same save.
- **Residuals.** (1) An account that signed up on a site without approval
  before it closed is already an active *Viewer* there and signs in with its
  password, confirmed or not. Blocking the confirmation does not sign it
  out or remove the row; an admin removes it on Team or rejects it on
  Registrations. (2)
  `CMS.save_site_registration/2` is an upsert whose omitted switches arrive
  as their defaults, which for this switch is the open direction. So a save
  that does not name `registration_closed` reads the stored value and writes
  it back (`CMS.Changes.KeepRegistrationClosed`), and is refused when that
  cannot be read; a call from code that leaves it out does not open a
  closed site. (3) A node on an
  older release ignores the column: during a rolling deploy, or after a
  rollback, it takes sign-ups and confirmations on a closed site. Operators
  have sites close only once every node runs the release. (4) `/account`
  shows a waiting unconfirmed applicant the resend button and the reset
  link on a closed site until they use one; both answer with the closed
  message, and the resend then takes the prompt away. (5) The
  default site's switch decides for every unconfirmed account that holds no
  membership at all, whichever site it signed up on.

### Security posture (`/editor/security-posture`, #2252)

`KilnCMS.Security.Posture`, `KilnCMS.Security.PostureReport`,
`KilnCMSWeb.SecurityPostureLive`. A read-only page that lists which security
settings are on. The guide is [Security posture](security-posture.md); the
policy is under "Security posture" in [policy-matrix.md](policy-matrix.md).

- **It discloses configuration, so it is gated twice.** The page is a map of
  what is off, which is what an attacker wants. It sits in the `:admin_routes`
  live session (the tier gate) and its one action is authorized by
  `Checks.OrgAdmin` on the request's site, which is the tenant and never an
  argument. Editors, viewers, admins of other sites and admins whose
  membership is still waiting are refused. **Run checks again** re-checks the
  tier, because the socket outlives the mount.
- **The deployment's lines are for platform admins only.** Which checks run is
  decided inside the action from the actor's effective platform role, not by
  the page: a site admin's report contains no `:deployment` entry at all. So
  only platform admins learn which platform admins lack an authenticator app,
  whether metrics, the API explorer or introspection are exposed, which
  administrators hold long-lived or read-write keys, and how far behind the
  release is. The per-site second-factor check leaves platform admins out, so
  a site admin does not learn their two-factor status either. The JSON
  endpoint applies the same rule: a site admin's key gets no `:deployment`
  entry.
- **Email addresses are shown on the page and nowhere else.** A site admin
  sees the addresses of that site's administrators and editors who have no
  authenticator app (until now, a site admin who is not a platform admin
  could not read another account). A platform admin also sees the addresses
  of platform admins without one, and each flagged API key's name and owner.
  They are in a result's `details`, which only the page renders. `facts`
  carry counts, booleans and short values, and the SDK contract forbids
  secrets and addresses in them, because they are published to monitoring
  (below). Nothing is stored or logged; the only copy kept is the monitoring
  snapshot, which has no `details`.
- **Monitoring over HTTP (#2521).** `GET /api/security/posture`
  (`KilnCMSWeb.SecurityPostureController`, `KilnCMSWeb.SecurityPostureJSON`)
  serves the report as JSON through a second action, `:snapshot`, under the
  same policy as `:run` and the same scope rule
  (`Posture.scopes_for/1`). What a key reveals:
  - **Credential.** A JWT or API key of an administrator of the request's
    site; a platform administrator's also gets the deployment's lines. A
    `:draft_write` key is refused by `forbid_if DraftWriteKey` on both
    actions, even if its owner has since become an admin. Note that a
    long-lived `read` key on an admin account now carries this map; the
    page could only be read through a signed-in session.
  - **Allowlist first.** The route is behind `:admin_allowlist_api` ahead of
    the rate limit and the credential plugs, so a caller off the list gets
    `403` `network_not_allowed` without learning whether its key is valid.
    The allowlist's JSON refusal details are neutral ("Not available from
    this network", "Temporarily unavailable") since they now answer more than
    sign-in.
  - **No details.** `Posture.without_details/1` empties every result's
    `details` before the report is cached, and the serializer picks each
    field by name, so no email address, key name, check description,
    duration or module leaves the server. A field added to `Entry` or
    `Result` stays private until the serializer names it.
  - **Facts and summaries are published data.** A plugin's `facts` and
    `summary` reach every admin of the site (site checks) or every platform
    admin (deployment checks) who holds a key. The SDK documents that.
    Every string is passed through `String.replace_invalid/1` and non-scalar
    fact values become `null`, so a bad result cannot break the encoding.
  - **Cache.** The detail-free report is kept 30 s in the node's Cachex,
    keyed by site and scope set (`KilnCMS.Cache.security_posture_key/2`), so
    a site admin is never served a platform admin's deployment lines, and one
    site's answer never another's. A burst of monitors runs the checks once
    per window; a busy answer is not cached. Every response is
    uncacheable: `cache-control: private, no-store`, or `no-store` on the
    allowlist's own refusals.
- **Three system reads.** The two second-factor rosters and the API key list
  read with `authorize?: false` (`User` reads are self-only; `ApiKey` reads are
  platform-admin only), each with its reason at the call site. They select
  only what the page needs (id, email, `totp_confirmed_at`; key name, access,
  dates and owner), and only counts and the addresses above leave the check.
  The other site checks read through their existing system grants
  (`:accounts`, `:admin_allowlist`).
- **Plugin checks are trusted code, contained.** A plugin's
  `Kiln.Security.Check` runs in the node with the core's privileges and no
  actor, like any plugin code: the page cannot stop it reading what it likes.
  What the page does limit is the damage to the report. Each check runs in its
  own task with a kill timer armed before it is called, so it dies at its
  deadline even after the page is gone; a raise, throw, exit, timeout or
  non-result is one "could not run" row, never a pass; checks run under their
  own supervisor (50 tasks per node) so they cannot starve the rest of the
  app; and every result passes `Result.sanitize/1`: summary and details are
  escaped text, a fix link must be a `/editor/` path, a "Learn more" link must
  be `https://`, and facts are held to scalars. A plugin cannot take a `core.`
  id or displace a core check.
- **Load.** Each report starts one task per check. A page refuses a rerun while
  one runs and within five seconds of the last; at most three reports of one
  site run at once per node (`with_slot/2`, a `Registry` count), and a full
  supervisor makes the extra checks "busy" rows rather than queueing them.
- **Residual risks.** (1) Work a check hands to another process (a `Task` it
  starts, a `GenServer` call it makes) is not killed at its deadline. (2) A
  check's metadata callbacks (`title/0`, `description/0`, …) are called before
  the deadlines start, in the report's process: a plugin whose metadata
  blocks holds up the whole page. (3) The admin-allowlist check reads
  `KILN_ADMIN_ALLOWLIST_DISABLED` on the node that runs the report, so in a
  cluster whose nodes disagree the line can change between page loads. (4)
  The per-site cap is per node: N nodes allow 3×N concurrent reports of one
  site; monitoring runs count against the same three. (5) Opening the page,
  or a platform admin's call to `GET /api/security/posture`, sends the update
  check when nothing is cached, below. (6) The monitoring snapshot is per
  node, so a cluster runs the checks up to once per node per window, and two
  answers a second apart can differ.
- **Plugin health over HTTP (#2571).** `GET /api/security/plugin-health`
  (`KilnCMSWeb.PluginHealthController`, `KilnCMSWeb.PluginHealthJSON`)
  serves the installed plugins' cached health through
  `KilnCMS.Security.PluginHealthReport`'s `:cached` action. What a key
  reveals, and what it cannot cause:
  - **Credential.** A JWT or API key of a platform administrator
    (`Checks.PlatformAdmin`: the effective platform role, so a live temporary
    grant counts and an expired one does not); `forbid_if DraftWriteKey`
    comes first. A site administrator is refused, even on their own site's
    host: which plugins are installed, at which versions, and which notices
    cover them, describe the whole installation, as on **System → Plugins**.
  - **Deployment-wide data, a site's gate.** The body is the same on every
    site's host and names no site. The only network gate in front of it is
    the admin allowlist of the site whose host the request uses
    (`:admin_allowlist_api`, ahead of the rate limit and the credential
    plugs), the same as for the posture's deployment lines and System →
    Plugins. A platform administrator's key used on the host of a site with
    no list answers from any network. A deployment-level allowlist is a
    follow-up.
  - **No request, ever.** The action reads `Kiln.Plugins.Health.cached/0`
    only: no `check/1`, no `warm/0`, not in the background. A cold node
    answers `200` with `state: "not_checked"`, so calling the endpoint tells
    hex.pm and the notices feed nothing, and a monitor polling it cannot be
    used to drive outbound traffic. The `POST` below is the one route on
    this surface that does.
  - **What leaves.** The serializer picks each field by name: the plugin's
    module (as `id`), name, source, package, versions, a status per
    dimension, notice ids, aliases, severity, source and `http(s)` link, and
    abandonment kinds with their structured values. Never a Hex retirement
    message, a notice's title or affected and patched ranges, the locked or
    registry checksums, the git ref, any sentence written for a person, a
    site id or the node's name. A field added to `PluginStatus` or `Notice`
    stays private until the serializer names it. Every string passes
    `String.replace_invalid/1`; a notice link that is not `http(s)://` is
    `null`.
  - **Cache.** None of its own: each read re-evaluates the node's cached
    fetch. Every response is `cache-control: private, no-store`.
  - **Residual risks.** (1) A long-lived `read` key on a platform
    administrator now carries the installation's plugin inventory. (2) The
    cache is per node: behind a load balancer one node can answer
    `not_checked` while another answers `fresh`, until a platform
    administrator's page visit, posture call or `POST …/check` fills it on
    that node.
- **Starting a plugin health check over HTTP (#3136).**
  `POST /api/security/plugin-health/check` runs
  `KilnCMS.Security.PluginHealthReport`'s `:check` action, which calls
  `Kiln.Plugins.Health.warm(force: true)` and answers `202` with a `state`
  without waiting. It is the supported way for a monitor to fill a cold
  node's cache, and it does send requests, so it is held tighter than the
  read:
  - **Credential.** As `:cached`, plus `forbid_if ApiKeyWithoutWriteAccess`:
    a `read` key is refused, so the key that only reads plugin health
    cannot drive outbound traffic. A bearer JWT or a `read_write` key of a
    platform administrator is needed.
  - **Shared console origin.** Still available then (ADR 0093, #3863):
    `:check` is the one entry of `ConsoleOrigin.power_neutral/0`. The
    endpoint reads a bearer credential only, never the session, so script
    on an org's pages has nothing of an admin's to send with it. And the
    action gives such a script nothing: it chooses neither what is asked
    nor where, learns only that a check started, and is under the floor
    below. System's **Check plugins now**, which does run on the session,
    stays refused there.
  - **Floor.** At most one forced round a minute per node, sharing
    `Kiln.Plugins.Health`'s `@force_key` with System's **Check plugins
    now**; a call under the floor answers `floored` and starts nothing (or,
    with nothing cached, an ordinary round, which a posture read would start
    anyway). One round per node at a time; a call during one joins it. A
    caller with many nodes behind a load balancer can make each node ask
    once a minute: N nodes, N rounds.
  - **Trail.** One `Logger.info` line per call, with the caller's user id
    and the answered state. No security-log event.
  - **Residual risks.** (1) A platform administrator's leaked `read_write`
    key or JWT, from an allowlisted network (or any network, on a site
    with no list), can make every node ask hex.pm and the notices feed once
    a minute, which tells them this installation's plugin list again each
    time; the `api` bucket (120 a minute per address) does not bound that
    further. (2) The call is in the server log only, which an operator
    must ship somewhere to keep.

### Security alerts (#2245)

`KilnCMS.Security.Alerts`, `KilnCMS.Security.AlertGate`,
`KilnCMS.Security.AlertDispatch`, `KilnCMSWeb.SecurityAlertsLive`. A
security log event of certain kinds tells the site's admins, or the platform
admins, by bell, email and webhook; see
[security-alerts.md](security-alerts.md). The decisions are
[ADR 0027](decisions/0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md),
[ADR 0028](decisions/0028-webhook-urls-are-credentials-masked-wherever-they-are-shown-exported-or-logged.md)
and [ADR 0029](decisions/0029-security-alert-email-stays-english-until-accounts-store-a-locale.md).

- **An alert cannot be forged apart from the log.** Nothing records an alert
  on its own: the event is written to the security log and the alert's window
  is claimed in the same transaction, so an event that rolls back raises
  nothing, and an alert always has its event.
- **An intruder cannot quiet the alerts without a word.** Turning a kind off,
  switching admin notifications off, changing, deleting, re-keying or
  auto-disabling a webhook subscribed to `security.*`, removing or demoting
  another admin, and changing the site's mail relay each write an
  `alerts_silenced` notice in the change's own transaction. A notice that
  cannot be written rolls the change back. No setting turns a notice off and
  no mute silences it. The platform's own switch for `api_key_rate_limited`
  is held to the same rule (#2811): turning it off writes a platform notice
  to every platform admin, the one who saved included, in the save's
  transaction, as well as the instance security log event.
- **A site's security log keeps at least the operator's minimum.** A site's
  retention window is `0` (forever) or at least
  `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` (90 days unless the operator
  changed it). Every write below it is refused, whoever the actor, platform
  admins included; a stored value below it reads as the minimum; and the
  prune never deletes an event younger than it. A write that shortens the
  window in force sends the site's admins an unmutable notice
  (`security_log_retention_lowered`), and the platform admins a platform
  notice when the site has member admins of its own, in the write's
  transaction: a notice that cannot be written rolls the write back. See
  [security-events.md](security-events.md#minimum-retention).
- **The mail does not depend on what a site admin controls.** Alert email
  goes through the instance relay (`KilnCMS.Mailer`), never the site's own
  SMTP relay, which a site admin can change.
- **What an alert carries.** No email address, user agent, secret or webhook
  URL. The client's address is cut to its `/24` or `/48` unless the site
  ticks **Show the full IP address in alerts**, and always for platform
  alerts. A `blocked_ip` alert's event records no address at all; the block
  rule it names is masked the same way.
- **Webhook URLs are credentials.** A Slack-format endpoint's URL is its only
  credential, since Slack checks no signature, so every endpoint's URL is
  masked (`KilnCMS.Webhooks.display_url/1`) wherever it is shown, exported or
  logged ([Webhooks (outbound)](#webhooks-outbound)). The list's **Select
  all** does not tick the `security.*` events, so an endpoint set up to
  mirror content does not start receiving client addresses and user ids.
- **Platform alerts stay out of other sites' origins.** A platform alert's
  bell row is in the default site. In any other site's console the platform
  admin sees only "N unread platform alerts" with a link to the default
  site's inbox: no headline, site name or address, because that console is
  another site's origin (residual risk 16).
- **An inbox says little about a person's other sites.** `/editor/inbox`
  tells an editor or admin of several sites how many unread notifications
  wait on each of the others, as a site name, a number and a link, and only
  for sites they are an active member of at that moment
  (`KilnCMS.Notifications.unread_on_other_sites/2`). While the console shares
  an origin with several organizations' sites, or that can't be told, it says
  only that there are some: a name or a number would tell the admin of the
  site it is read on where else that person works (residual risk 16). With a
  console host, what remains is that the other site's admin allowlist,
  second-factor requirement and idle timeout were not applied to the session
  that reads its name and number, so nothing more than those may be shown.
- **Rate-limit alerts cannot be spent by forged keys.** See "A key used
  beyond its normal rate" under GraphQL, JSON:API and REST above.
- **Residual risks.** (1) A notice goes to the site's member admins, so it
  reaches the owner of an account an intruder is using only through that
  owner's email. (2) Alerts are delivered by a job every minute; an alert
  older than a day is never sent, and a delivery that fails 10 times is
  stamped failed and emits `[:kiln_cms, :security, :alert_failed]`. (3) The
  blocked-address and
  rate-limit gates are per node, so on a cluster a summary can count up to
  about 20 networks per node, and a rate-limit refusal alerts only on a node
  that recently verified the key
  ([Running more than one server](security-alerts.md#running-more-than-one-server)).

### Backup download (part of #2225)

`POST /editor/backups/download`. `KilnCMS.Backups.Run.Actions.Download`
(`Backups.Run` `:check_download` and `:download`),
`KilnCMSWeb.BackupDownloadToken`,
`KilnCMSWeb.BackupDownloadController` and the History rows of
`KilnCMSWeb.BackupLive`. A platform admin downloads one local file of a
backup; the guide is
[Download the files of a backup](backups.md#download-the-files-of-a-backup)
and the decision is
[ADR 0089](decisions/0089-a-platform-admin-downloads-a-local-backup-file-through-a-one-minute-link-and-never-while-the-console-shares-an-origin.md).

The asset is the largest one Kiln holds: a database dump is every
organization's content, accounts and password hashes, and a media set is
every upload.

- **Who.** A platform admin only: the actions' one policy is
  `authorize_if Accounts.Checks.PlatformAdmin`, so the `:backups` system
  actor, org admins (the default org's included), editors, viewers and
  anonymous callers are refused. The page's handler re-checks
  `platform_admin?` at the click, and the controller re-checks it before
  anything else, so an admin demoted or a grant expired since the click is
  `403`.
- **The link.** Minted at the click, never at render: a `Phoenix.Token` under
  its own salt, good for 60 seconds, naming the run, the file, the user, the
  browser session's jti (#2490) and the click node's backup-directory id.
  Another user's, another session's, a forged or an expired one is refused.
  It travels in a CSRF-protected `POST` body, so `:filter_parameters` keeps it
  out of every log line (an older node's included) and it never enters the
  browser's history or downloads list. `GET` and `HEAD` answer `405` and touch
  nothing.
- **The path never comes from the client.** The token's file name is
  compared byte for byte with the names `Artifact.checked_files/2` derives
  from the run's own row (the files and sidecar of each artifact), after a
  shape check (at most 255 bytes, no `/`, `\` or NUL). The path is built from
  `Backups.dir/0`, the kind's subdirectory and the matched name, and must
  stay under that subdirectory. `File.lstat` must find a regular file, so a
  symlink is refused; `.partial` files, markers, `manifest.json` and files
  marked pruned here are never served; only `:app` and `:imported` rows are
  (an origin a later release adds is refused until it has its own decision).
  Every file refusal is the same `404`.
- **Audited before bytes.** `:download` records `backup_downloaded` in the
  instance security log as its last check, after the file opened for
  reading, and returns the path only once the event is written. An event that
  can't be written is `503` and nothing is sent. The page's click runs
  `:check_download`, which writes nothing.
- **Re-checked at the send.** The controller `lstat`s the path again right
  before `send_file` and sends only the same regular file (inode, device,
  size, mtime) the checks saw.
- **Bounded.** The `:export` budget, 10 a minute per account per node, shared
  with the content-list and security-log exports, charged before the token is
  verified so guessing tokens costs too. The response is an
  `application/octet-stream` attachment with `cache-control: no-store`,
  `x-content-type-options: nosniff` and `x-robots-tag: noindex`.
- **Refused while the console shares an origin.** Both actions refuse while
  `KILN_CONSOLE_HOST` is unset and there is more than one organization, or
  while that can't be told: an organization count that can't be read, or a
  `KilnCMSWeb.Tenant.OrgCount` verdict other than `:single`. That fails
  closed, unlike the boot warning `Tenant.console_shares_origin?/1`. The
  count is read by `Tenant.org_count/0`, an advisory probe that reads with
  `authorize?: false`; it decides only whether to refuse, and fails toward
  refusing. See residual risk 16 below for what this does and does not close.
- **Several nodes.** A row pinned to a backup directory (#2539) is served only
  from that directory, and a directory id that can't be read refuses. A
  request that reaches a node whose directory id differs from the click
  node's is `409`, not a bare `404`.

Residual risks:

- **A link can be replayed within its minute by the same session.** It is not
  single-use. Each request is checked again, charged against `:export` and
  recorded again, and it works only with that browser session's cookie.
- **A file that changes in the last moment leaves an event for bytes not
  sent.** The event is written before the send. A file replaced, removed or
  swapped for a symlink between the checks and the send answers `404` with
  nothing sent, and the server log has a warning saying the event was
  recorded for bytes that were not sent. A swap between the second `lstat`
  and `send_file`'s own open needs write access to `BACKUP_DIR`, which is
  already total compromise.
- **A single-organization install with `KILN_CONSOLE_HOST` unset can
  download.** Following residual 16's verdict, the org admin and the operator
  are then one party, so an org admin's code injection can reach a platform
  admin's download. This is an open question for the owner (ADR 0089).
- **A stolen platform-admin session on an isolated console can download.**
  The event names the admin, the address and the user agent, and the server
  logs each sent file, but `backup_downloaded` raises no security alert.
  Whether to add an optional, off-by-default platform alert kind is an open
  question for the owner (ADR 0089).
- **Unpinned rows on nodes with no directory id.** For an imported or
  pre-#2539 row, when neither the click node nor the answering node has a
  `.kiln-dir-id`, the `409` can't fire, and the answering node serves its own
  file of that name: the same name, checked against the same row, possibly
  another node's copy.

### Backup encryption keys (part of #2224)

`KilnCMS.Backups.Crypt`, `KilnCMS.Backups.Crypt.Config` and
`KilnCMS.Backups.Seal`, decided in
[ADR 0112](decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md).
With a key or recipient set, every new backup (in-app, pre-migrate and
`scripts/backup.sh`) is written as age files to post-quantum recipients
(#3824). With none set, backups are plaintext at rest (see Backup download
above), and so are backups taken before encryption was set.

- **A configured key never sits in application config, a log or the page.**
  In key mode the app keeps only where the key is and its public key id, and
  reads the key again at use. The Settings tab shows "Set" and the short key id.
  A refused value stops the boot with an error that names the variable, not
  the value; these variables are never read through the config readers whose
  warnings carry raw values. `Crypt.Identity` and the expanded key redact
  themselves in `inspect/2`. Failures inside `:crypto` are rescued and
  replaced rather than re-raised, so the key is not in a stacktrace's
  arguments.
- **A key generated on the setup page is shown once** (#3824). It is held
  only by that page's own process, in a struct that redacts itself in
  `inspect/2`, until the admin confirms they saved it or the page closes.
  It is stored nowhere. No form field or event carries it back, and the
  browser builds the download from the text on the page, so no route serves
  it. Generating is refused while the console shares an origin (residual 16).
  The box that checks a public recipient refuses a secret pasted by mistake
  without showing it, and its parameter is one the log filter masks.
- **Fail closed.** A node without ML-KEM-768 refuses to boot with a key set,
  and refuses every encrypt and decrypt. There is no classical fallback.
  A backup asked to be encrypted that can't be (no ML-KEM-768, a recipient
  that doesn't parse, more than 16 keys, no `age` 1.3 for `backup.sh`, a
  failed seal) fails; it is never written in plaintext instead. Each run
  records the recipients it started with, and a resume under another
  setting is refused, so one backup never mixes plaintext and ciphertext.
- **Plaintext on the way.** The dump and each media part are written in
  plaintext first, to a file created owner-only before the tool writes it,
  then sealed, and the plaintext removed. A crash between the two can leave
  that file until the next run's sweep of abandoned partials. A backup
  step's error reports to Sentry drop their stack frames' variables
  (`KilnCMS.Jobs.PrivateArgs.frames_private?/1`), since a frame can hold the
  plaintext being sealed. `backup.sh` hands recipients to `age` through a
  pipe and the key only to `age-keygen`'s standard input, never in argv.
- **Residuals.** (1) *Key mode puts the key on the node.* A compromised
  node can read every backup encrypted to it. Recipient mode, or key mode
  with an offline recipient whose key never touches the node, keeps old
  backups out of a compromised node's reach. (2) *The ML-KEM key expansion
  is Kiln's own code and not constant-time* (ADR 0112, "The one exception to
  ADR 0109"). Its timing depends on the secret seed. It runs locally, once
  per parse of the operator's own key, never on attacker input; it is
  checked against the age spec's example and the CCTV vectors. (3) *Losing
  the key loses the backups*, by design: there is no escrow. (4) *A node on
  an older release ignores the setting* for the backups it starts or
  resumes itself, and a rollback to 1.17.x with the setting kept writes
  plaintext without saying so. It can't run a step of a backup a newer node
  started encrypted: those are queued as `sealed:<step>`
  (`KilnCMS.Backups.JobStep`), which an older release's unknown-step guard
  (#2225) snoozes and then cancels, writing nothing. Its own resume of an
  encrypted backup still rebuilds it in plaintext. (5) *A key generated on
  the setup page crosses the server's memory, the LiveView connection and
  the admin's browser.* A server or browser already compromised at that
  moment can keep it, and a copy may stay in a synced Downloads folder or
  the clipboard history. A key made offline with `age-keygen -pq` avoids
  this: only its public recipient reaches the server. The page offers that
  way first and says why.

### Accounts held after a database restore

`KilnCMS.Accounts.RestoreHold`, `scripts/restore.sh`, `User`
`:approve_restore_hold`. Operator steps:
[Approve the held accounts before reopening](backups.md#approve-the-held-accounts-before-reopening);
the console flow:
[Approve accounts held after a restore](account-administration.md#approve-accounts-held-after-a-restore).

- **Threat.** A restored database brings every account back as it stood
  when the backup was taken: the editor removed since, the admin whose
  password leaked since, with the passwords and passkeys they had then.
  Ending the restored sessions, API keys, invitations and updater
  credentials does not touch those credentials.
- **Mitigation: a hold, written by the script.** `restore.sh db`, `drill` and
  `end-access` hold every account that is staff in the restored database,
  except the one admin `RESTORE_KEEP_ADMIN` names (required for `db` and
  `end-access`, optional for `drill`): a sentinel replaces the
  password hash (bcrypt refuses it on any release) and the account's
  passkeys are deleted. The app treats the sentinel as held at every door
  that turns a credential into a session (password, passkey, magic link, the
  instance's and a site's single sign-on, remember-me, API key, reset and
  confirmation links, an invitation's accept), and `Token` `:store_token`
  refuses a session token for a held account as a backstop. Background work
  restored with the database checks the hold where the held account is a
  recipient or the one acting.
- **No enumeration.** Each door fails as for an unknown account, and the
  password read pads a held account's refusal with a bcrypt round
  (`Preparations.RefuseRestoreHeld`, `pad_timing?: true`), so neither the
  answer nor its timing tells a stranger an account is held. Only a site's
  single sign-on, after the provider vouched for the address, and an
  invitation's accept page say why.
- **Who lifts it.** A standing platform admin only (a temporary one is
  refused), and not while the console shares an origin with the sites.
  Approval sets a password nobody knows and emails a reset link; it is
  recorded as `restore_hold_approved` in the instance security log, in the
  approval's transaction.
- **Residual: an older release ignores the hold.** v1.14.1 and earlier
  refuse the sentinel password and find no passkey, but honor magic links,
  reset links and single sign-on for a held account. A held database must
  not be served by one; to roll back around a restore, restore with
  `RESTORE_KEEP_ACCOUNTS=1` and review the accounts by hand.
- **Residual: a restore made another way holds nothing.** Only
  `restore.sh` writes the hold; `RESTORE_KEEP_ACCOUNTS=1` skips it on
  purpose. See
  [End the access in a database restored another way](backups.md#end-the-access-in-a-database-restored-another-way).
- **Residual: a held account keeps its tier.** Roles, memberships, grants,
  the authenticator app and recovery codes are untouched, so `/setup` stays
  closed; a release a held admin scheduled still goes live, attributed to
  them. Why: [ADR 0101](decisions/0101-a-restored-staff-account-is-held-by-a-sentinel-restore-sh-writes-into-its-password-hash.md).

### Admin second-factor reset (#2536)

A person who loses their authenticator app and every recovery code, with no
passkey, is locked out of any site that requires a second factor (#2247).
`User.:reset_second_factor` is the way back: it clears the authenticator app
and recovery codes, destroys every passkey and revokes every token, in one
transaction, and evicts the live sockets after the commit. It is the most
direct way to strip a second factor that exists, so:

- **Who.** A standing platform admin only: `PlatformAdmin` plus
  `Validations.StandingAdminOnly`, as `:approve_restore_hold`. A temporary
  grant, a site admin, an editor and a viewer are refused.
- **Proof now.** The admin re-proves their own second factor
  (`CMS.Changes.SaverVerifiedSecondFactor`): a session that verified one in
  the last 15 minutes, or a current code charged to the admin's shared
  budget. A stolen or unattended admin session cannot reset anyone on its
  own; an admin with no factor cannot reset at all.
- **Whom.** Never the admin's own account (Settings, where turning the app
  off asks for a code). Only a live member of the console's site, decided on
  the locked row, so the event lands in a log that site's admins read. An
  erased account and one with nothing to reset are refused and record
  nothing.
- **Seen.** One `second_factor_reset` in the site's log (raising
  `two_factor_disabled` to the site's admins) and one in the instance log,
  both in the transaction: if either cannot be written, nothing is reset. The
  person gets one email after the commit naming the admin by display name.
- **Shared origin.** Not in `ConsoleOrigin.power_reducing/0`: it opens the
  account to whoever next proves its password, so a site's injected code on a
  shared console origin must not be able to drive it (ADR 0093).
- **The passkeys** go through `Passkey.:forget_on_second_factor_reset`,
  declared above the admin bypass and admitting only
  `SystemActor.new(:second_factor_reset)`, so no person can use it to skip
  `:destroy`'s step-up.

**Residual.** Until the person enrolls again, their password (or an emailed
link) alone signs in wherever no site requires a factor; where one does, the
enrollment rules hold them first, including the email proof for a password
session past the deadline. The admin's check that it is really the person
asking happens outside Kiln.

**A platform admin's account (#3844).** The console refuses it, standing or
temporary, on the locked row (`Errors.PlatformAdminTarget`), so a stolen or
unattended admin session cannot open another admin account. The reset is
`User.:reset_second_factor_from_server`, run by
`KilnCMS.Release.reset_second_factor/2` through `bin/kiln_cms rpc` as the
`:release_second_factor_reset` system actor, whose policy is the first in
`User`'s block, above every bypass: shell access to the host is the gate.
It writes a platform notice in the transaction (every platform admin, by
email and in the bell; one that cannot be written rolls the reset back) and
records `second_factor_reset` with `via: release` in the instance log and
in the log of each site the account belongs to, never another site's, so
no unrelated site's admins or webhooks learn of the account. A single-admin
install recovers this way. **Residual:** someone with a shell on the host
can reset any account; the platform admins are told, but after the fact.
Cooling-off and a second admin's approval were considered and left out.
**Residual:** the refusal reads the account's tier when the reset runs, so a
standing admin session can demote another admin (`:manage_access`, or end a
temporary grant), reset them from the console, and promote them back. Each
role change records an event and raises the platform `new_admin` /
`platform_role_changed` alert, so it is seen, but the reset itself is then
the console's, not the server's.
**Residual:** `Passkey :destroy`'s platform-admin bypass can still remove
another admin's passkeys one by one (with the step-up); no page offers it
for another person's passkey today.

### Backup ping URL (part of #2229)

`KilnCMS.Backups.Schedule`'s `ping_url`,
`KilnCMS.Backups.Schedule.Validations.PingUrl`,
`KilnCMS.Backups.Run.Changes.EnqueuePings` and
`KilnCMS.Backups.PingWorker`. A platform admin gives an in-app backup
schedule a dead-man's-switch check URL, and the app requests it (or
`<url>/fail`) after each scheduled backup; the guide is
[Ping an outside check after each scheduled backup](backups.md#ping-an-outside-check-after-each-scheduled-backup).

It is an admin-entered URL the server dials from inside the deployment: an
SSRF surface of the same shape as an admin-entered backup endpoint, and
mitigated as
[ADR 0069](decisions/0069-an-admin-entered-backup-endpoint-is-pinned-per-call-and-only-the-operator-opens-private-hosts.md)
decides for those.

- **Who.** Setting it is a schedule `create` or `update`, the platform
  admin's alone. Recording a ping (`:record_ping`) is the `:backups` system
  actor's alone, so no person can mark a check as pinged.
- **Checked on save.** `Validations.PingUrl` runs `KilnCMS.Webhooks.SafeUrl`
  when the URL is set or changed: `http(s)` only, and `https` only in
  production; no `localhost`, `.local`, `.internal` or metadata name; no
  host that is or resolves to a private, loopback, link-local or otherwise
  reserved address. A URL with user info (`user:pass@`) is refused too,
  since the mask would drop that credential without saying so. Ports are
  not restricted.
- **Checked and pinned on every request.** The worker dials only through
  `KilnCMS.SafeFetch`, which checks the URL again, resolves it once and
  connects to that address, so a name that resolves to a private address
  by the time of the ping is refused, not dialed. The `/fail` URL is
  derived from the stored one (same host) and goes through the same check.
- **What the answer can do.** Nothing beyond its status. No redirect is
  followed. The body is cut off at 1 KiB and never read, stored or logged.
  `last_ping_error` holds one of Kiln's own sentences ("answered HTTP 404",
  "timed out", "refused: the URL …"), and a job's error is a fixed atom
  (`:timeout`, `:transport`, `:dns`, `:http_5xx`), never SafeFetch's text.
- **Bounded.** One `GET` per schedule per scheduled backup, on the
  `webhooks` queue (the outbound HTTP to hosts an admin chose), with 5 s to
  connect and 5 s to answer, and five attempts.
- **No private-host allowlist.** Unlike `BACKUP_S3_PRIVATE_HOSTS`,
  `BACKUP_SFTP_PRIVATE_HOSTS` and `BACKUP_WEBDAV_PRIVATE_HOSTS`, nothing
  opens a private host to a ping URL.
  An operator whose check is on the internal network keeps it on cron's
  `BACKUP_PING_URL`, which only `scripts/backup.sh` requests.
- **The URL is a credential**
  ([ADR 0028](decisions/0028-webhook-urls-are-credentials-masked-wherever-they-are-shown-exported-or-logged.md)):
  whoever holds it can ping the check, and so hide a backup that stopped.
  The attribute is `sensitive?`. The edit form is never pre-filled with
  it, and the card and form show it through `KilnCMS.Webhooks.display_url/1`.
  Job args carry ids only. Logs carry the masked URL, telemetry none, and
  the security log names the field that changed, never its value. The
  staging scrub clears it, so a clone never pings production's check.

Residual risks:

- **It is stored in the clear.** A database dump or backup holds it, and a
  database restored elsewhere pings the original's check until the URL is
  changed.
- **A platform admin can still make the server request any public
  `https://` URL** once per scheduled backup. That is the feature; the
  request carries no credential of Kiln's and its answer is not read.
- **An older release's staging scrub doesn't clear it**, so a clone made
  with one keeps production's ping URL. That release has no ping worker and
  sends nothing, but the clone pings production's check once rolled
  forward, unless it is scrubbed again first.

### Malware scanner (part of #2263)

`KilnCMS.AntiVirus` sends files to the operator's ClamAV daemon. One surface
reaches it: files sent by anonymous visitors through a public form's file
field, and only after the checks listed under
the section "Files attached to form entries".

- **It fails closed.** A file is clean only when the whole of it was sent and
  the daemon then answered exactly `stream: OK`. Not configured, unreachable,
  slow, busy, cut short, too long, an unknown answer, an `OK` seen while the
  file is still being sent, and a crash in the client are all errors, and a caller must refuse on them.
- **One daemon can't hold a request.** One deadline covers the wait for a slot,
  the name lookup, the connection, every send and every read, so a peer that answers a byte at a
  time gains nothing. At most 4 scans run at once on a node and 16 wait; the
  slot of a killed request is freed.
- **The address is the operator's**, from the environment and never from a
  site's settings, so it is not an SSRF vector and private addresses are
  allowed.
- **What the daemon writes is untrusted.** A reply is capped at 4 KB, and a
  signature's name loses its control characters before it is logged.
- **Residual: the link is plain.** `clamd` has no password and no encryption.
  Whoever controls the network between Kiln and the daemon can read the files
  and answer `OK`. Use a socket or a private network.
- **Residual: `OK` is only as good as the daemon's settings.** By default
  `clamd` answers `OK` for a file it stopped scanning at one of its limits, and
  for one it can't decrypt, and nothing in its protocol tells Kiln. The
  settings that change that are in
  [environment-variables.md](environment-variables.md#malware-scanner-clamav-2263).
- **Residual: signatures.** A scanner finds what it has a signature for. A
  clean file is not a safe one.

### Other outbound calls
`Kiln.Updates` (the kilncms.dev release feed, then GitHub releases;
admin-triggered from System, or from Security posture when no answer is
cached, and the feed's `links.next` is followed only on its own
origin),
`Kiln.Plugins.Health` (hex.pm's package API for each plugin locked from
hex.pm, and the security notices feed; on the same platform-admin triggers,
one round per node at a time, which System, Security posture and **Check
plugins now** join rather than repeat, and bounded at 75 s, a package not
reached by then not asked; also when a platform administrator calls
`POST /api/security/plugin-health/check` (#3136), forced, at most one forced
round a minute per node, a floor shared with **Check plugins now**;
never on a read of `GET /api/security/plugin-health`, through `SafeFetch`, the feed's `links.next` followed only on its own origin
and at most five pages; package names are checked against Hex's naming rule
before they are put in a URL),
`Kiln.SecurityNotices` (the same security notices feed, fetched once per
node and shared by `Kiln.Plugins.Health` and the `core.security_notices`
posture check; that check asks only while `KILN_UPDATE_CHECK` is on, on the
same platform-admin triggers plus System's **Check now**, and logs only
notice ids, never a notice's text or links),
Meilisearch (the operator's instance — a site's own is below), S3/MinIO, the
mailer, and the LLM providers behind `/api/ask` and
SEO drafting, and the breached-password check (`api.pwnedpasswords.com`, a
fixed host, 5-character hash prefix only, through `SafeFetch`; below),
all make outbound requests to *operator-configured or fixed*
endpoints, not user-supplied ones — so they are not SSRF vectors in the way
webhooks and read-back checks are. The exceptions are a site's own SMTP relay (#1322) and AI
endpoint (above), which are tenant-chosen and SSRF-checked, and
`KilnCMS.Unsplash`: its API host is fixed, but the image URL an import downloads
comes from Unsplash's response, so every Unsplash request goes through
`SafeFetch` — pinned, each redirect hop re-validated, and capped at the image
upload ceiling (#1653). Note that `/api/ask` lets an anonymous caller drive an outbound
LLM request; it is config-gated and rate-limited under `:api`, but it is a cost
amplification surface.

### ActivityPub inbox (`POST /actor/inbox`, #491)
Off unless both the deployment (`KILN_FEDERATION_ENABLED`) and the site turn it
on. Every activity the inbox acts on must carry an HTTP Signature, and the key
that verifies it lives in the sender's actor document — so authenticating costs
an outbound GET to a URL the unauthenticated caller named. That fetch is kept
behind everything that can be decided without it (#1665): only a `Follow` or
`Undo{Follow}` addressed to this site's actor needs one at all, and even that
one is refused with no request made unless the `Signature` header parses,
covers `(request-target) host date digest`, carries a `Date` inside the
five-minute window and a `Digest` matching the raw body, and names a `keyId`
belonging to the activity's own `actor`. What remains is the irreducible part —
a well-formed request for an actor URL the caller chose still costs one fetch,
because telling a forged signature from a real one needs the key. That fetch
goes through `SafeFetch` (pinned address, no redirects, 128 KB cap), is cached
per actor for ten minutes in a capped table, and sits under the route's per-IP
`:api` bucket. A verified signature is then recorded in the replay store, and
the fetched document must have been served from the URL it claims as its `id`.
See [Federation](federation.md#security).

### A site's own Meilisearch instance (#1558)
The one outbound integration above whose endpoint a **site admin** chooses
rather than the operator — on a hosted deployment, a tenant. It carries two
things out: the site's public content, and a bearer key.

- **SSRF** — the URL is tenant-supplied, so it is treated like a webhook
  target: HTTPS only, no userinfo/query/fragment, and refused if it resolves
  to a private, loopback, link-local or metadata address — at save
  (`Validations.SearchUrl`) and on every request, which goes through
  `KilnCMS.SafeFetch` (resolved once, connected to by address, TLS verified
  against the name, no redirects, 5 MB response cap). A refused or failed
  request's status reaches only the job log and the site admin's own page.
- **Credential exfiltration** — the key is database-only. There is no env-var
  or file source a tenant could aim at `SECRET_KEY_BASE`, and a site's request
  is built from its row alone: the operator's `MEILI_MASTER_KEY`, URL and index
  never ride along (pinned by `SiteInstanceIsolationTest`, with operator
  credentials planted).
- **Cross-tenant disclosure** — the fail direction. A site instance that can't
  be used (unreadable row, undecryptable key) never falls back to the
  operator's: indexing holds and retries, and `search/2` errors so the caller
  uses Postgres search rather than an index that holds other sites' content.
- **What leaves** — the same public-only documents the operator's index gets
  (#1006, #496). The settings page says so above the form; add the site's
  provider to your DPA if you host sites for others.
- **Accepted** — the site admin chooses who runs the instance, and whoever runs
  it can read (and alter) what is in it. That is the site's choice about its
  own public content. A site moving off an instance leaves its documents
  there.

### Object storage
- **Credential exposure** — S3 keys come from env, never committed.
- **Bucket scope** — keep the bucket public-read for delivered variants only.

### A site's own sign-in provider (`/editor/site-sso`, #1561)
A site admin can point their site's sign-in page at an OpenID Connect provider
they choose. On a hosted deployment that admin is a tenant, the provider is
theirs, and accounts belong to the whole deployment — so the provider is treated
as able to assert *anything*, and what it may achieve is bounded by Kiln, not by
the provider. See [sso.md](sso.md#per-site-providers).

- **Asserting someone else's address** — a provider is honored only for email
  addresses in a domain the site verified by DNS (a `_kiln-sso.<domain>` TXT
  record carrying a per-site random token), re-checked on every sign-in, exact
  domains only, and only with `email_verified` true. DNS control implies control
  of the domain's mail, so this concedes nothing beyond what a password-reset
  email to that domain already would.
- **Reaching another site** — a site's provider never signs in an account with
  access anywhere else: a platform admin (standing or temporary), a member of
  any other organization, or a membership-less account whose global
  role reaches beyond the site. A **plain viewer** membership elsewhere is not
  access ([ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)):
  `:viewer`, with no live grant, audiences, custom role, scopes or
  field grants. It reads what an anonymous visitor reads, the same as the
  membership-less viewer this rule always admitted, and a registration still
  pending or rejected grants less than that. Every other column refuses,
  and a test fails when a membership column is added without deciding which
  side it falls on. Checked at every sign-in, in
  `KilnCMS.Accounts.SiteSso.Admission`. Since #2489 a browser session is bound
  to the site it signed in on and is signed out on another site's host
  ([ADR 0090](decisions/0090-a-browser-session-is-bound-to-the-site-it-signed-in-on-and-is-signed-out-on-another-sites-host.md)), but the binding stops a cookie replayed on
  another site, not an account that later gains access elsewhere, so the
  guarantee is still made at admission. **Accepted:** a session such a provider
  minted before the account later gained access elsewhere keeps working until
  it ends — no wider than the mail-control concession above.
- **Joining the site** — an existing account the rules admit gets a row on this
  site and no other: a plain viewer, or a pending one where
  `approval_for_site_sso` is on
  ([ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)).
  The rules are asked again on the account and rows as re-read under the
  account's lock. A row already there, in any status, is left as it is, so the
  provider can't undo a rejection. **Accepted:** someone an admin removed from
  the site, with no rejected row left, becomes a viewer again by signing in
  through the provider the site itself chose; with the switch on they wait
  instead, and can be rejected.
- **Pre-registered accounts** — an unconfirmed account is never handed to a
  provider's user (it may have been registered in advance by someone else).
- **Identity collisions with the operator's provider** — none possible: the
  site flow is not an AshAuthentication strategy, writes no `UserIdentity` row,
  and matches only by verified email. The operator's `OIDC_*` provider is
  unchanged.
- **Token forgery** — Assent's OIDC callback with state, nonce and PKCE, the ID
  token checked for `iss`/`aud`/`azp`/`exp`, and `RS256` only: `alg: none` and
  `HS*` (verifiable with the client secret, which this server also holds) are
  refused. (The operator's provider is held to one algorithm in the same way:
  the one `OIDC_ID_TOKEN_ALG` names, `RS256` or `ML-DSA-65`.) The flow's parked
  parameters are bound to the org that started it,
  single-use, and expire after ten minutes.
- **SSRF** — the issuer must be `https://` and pass `SafeUrl` at save; every
  request the flow makes — discovery, the token endpoint (which is sent the
  client secret), the signing keys — goes through `KilnCMS.SafeFetch`, pinned,
  no redirects, 256 KB cap. The discovery document must name the same issuer,
  and `https://` endpoints.
- **Secret disclosure** — the client secret is vault-encrypted, write-only, and
  database-only (no env-var or file indirection a tenant could aim at
  `SECRET_KEY_BASE`). A rotation that orphans it makes the site's SSO
  unavailable; it never falls back to the operator's provider
  ([secrets-rotation.md](secrets-rotation.md)).
- **Second factor** — a site-provider sign-in completes through
  `AuthController.success/4`, so a TOTP-enrolled account is still asked for its
  code.

#### A site's own bucket (`/editor/site-storage`, #1559)
A site admin — a tenant, on a hosted deployment — can point the site's new
uploads at their own S3-compatible bucket. That makes the site admin the one
choosing a host this server sends signed requests and file bodies to:

- **The destination** — the endpoint must be `https://host[:port]`, is
  SSRF-checked at save (`Validations.StorageEndpoint`), and is re-checked and
  pinned every time a profile is resolved: `KilnCMS.Storage.S3.ReqClient`
  connects to the checked address (SNI and certificate verification on the
  name, via `KilnCMS.SafeFetch`'s connect target) and follows no redirect.
- **Exfiltrating the operator's credentials** — the site's ExAws config is
  built from the site's settings alone and passed to
  `ExAws.Operation.perform/2`; `ExAws.request/2` would merge the operator's
  `:ex_aws` config (session token, endpoint, instance-role lookup) underneath.
  `SiteStorageIsolationTest` plants operator credentials and checks no request
  or presigned URL carries them. The secret is database-only (no env-var or
  file source), so it cannot be pointed at `SECRET_KEY_BASE`.
- **The site's own secret** — write-only in the form and vault-encrypted. A
  blank secret is carried to a new bucket only on the same endpoint, region
  and access key, so a co-admin cannot aim the stored key at a host of their
  choosing. (SigV4 never sends the secret anyway; only signatures, scoped to
  the host they were made for.)
- **Falling back** — a site whose bucket is set but unusable (unreadable
  settings or secret, refused endpoint) has its uploads refused. Nothing is
  written to, or read from, the operator's bucket in its place.
- **Cross-site reads** — every media row records its profile, and a profile is
  resolved tenant-scoped to the row's own site, so a row cannot name another
  site's bucket.
- **CSP** — the site's public base URL origin (a plain host name, validated)
  is added to that site's own `img-src` and `media-src`
  (`KilnCMSWeb.Plugs.SiteStorageCsp`); never `script-src`, never another site.

## Account enumeration by surface (#2255)

The question for every screen or endpoint that takes an email address or other
identifier: can a stranger tell, from the response, whether an account exists?
Each surface below was audited, and where a known and an unknown address
differed, the difference was removed. Every row has a test under
`test/**/enumeration_*` that compares the two responses **whole** (status,
redirect, headers that carry a credential or a challenge, the complete flash and
the complete body) through `KilnCMS.EnumerationAssertions`. A substring check
would pass when one side also said "no such account" three lines further down,
so none is used. The control for each refusal is that the test pins what the
answer actually says, so "equal" cannot mean "equally empty".

"Indistinguishable" means in the response. The one difference that is
deliberately left is in the **owner's inbox**: mail goes to the address that
was named, never to the person who named it.

| Surface | Result | Tested in | Residual |
| --- | --- | --- | --- |
| Browser sign-in (form and LiveView submit) | Wrong password for a known address and an unknown address: same page, same redirect, same flash ("Email or password was incorrect"). An unknown address still pays for one bcrypt check. | `enumeration_sign_in_test.exs` | Lockout owner mail (below). |
| Headless sign-in (`POST /api/auth/sign_in`) | Same generic 401 for both, with the simulated hash for an unknown address. | `enumeration_sign_in_test.exs` | None beyond timing. |
| Human-verification challenge (#2249) | A known and an unknown address are asked at the same attempt and refused with the same error, page, redirect and API body: the account axis keys on the submitted string and the address axis on the caller's IP. A refused attempt runs no bcrypt for either. | `accounts/sign_in_challenge_test.exs`, `challenge_auth_test.exs` | None. |
| Per-account sign-in budget | A known and an unknown address run out at the same attempt and get the same refusal, because the budget keys on the string typed. | `accounts/enumeration_throttle_test.exs` | Lockout owner mail (below). |
| Password reset request | Form, plain POST and the action answer `:ok` / the same page and flash for both. A spent mail budget (`mail:password_reset`) still answers as for an unknown address. | `enumeration_request_forms_test.exs`, `accounts/enumeration_throttle_test.exs` | Owner-only mail; request-time timing not equalised (below). |
| Magic link request | As password reset (`mail:magic_link`). | same | Same. |
| Registration (`register_with_password`, form and POST) | **Changed.** A known and a new address both get "Check your email - we have sent instructions for what to do next." and a redirect to `/sign-in`; neither is signed in. A known address creates no row and its owner is mailed a notice. Both pay for exactly one bcrypt hash. A real validation error (a short password) is still shown, alike for both. | `enumeration_registration_test.exs` | Owner-only mail; concurrent race (below). |
| Registration with self-registration off | A known and an unknown address are refused with the same error, and nobody is mailed. | `enumeration_registration_test.exs` | None. |
| Registration on a site that closed registration (`SiteRegistration.registration_closed`) | A known and an unknown address are refused with the same error (`RegistrationRefused`, `:closed`) before the address is looked up or a password hashed; the POST redirects both to `/sign-in` with "Registration is closed on this site.", no row is written and nobody is mailed. | `accounts/registration_closed_test.exs`, `registration_closed_test.exs` | None. |
| Email confirmation link | A made-up token, a used one and one for a deleted account are refused alike; the page the link opens is the same for a real token and a made-up one. | `enumeration_confirmation_test.exs` | None. A token is mailed only to the address it names. |
| Newsletter subscribe | New, pending, confirmed and unsubscribed addresses get the same page. A malformed address is the one distinct answer and says nothing about anyone. | `enumeration_newsletter_test.exs` | Owner-only mail; pending address can be re-mailed, within a per-address budget (below). |
| Site SSO (`/editor/site-sso`) | An existing account, an account with access only on another site, an unconfirmed account, and an invite-only refusal share one answer; a site that closed registration answers with a sentence of its own, the same for an address with an account and one without (`SiteSsoController.message/1`); an existing and a new account are both signed in with the same response. Under invite-only, an expired, revoked or other site's invitation, or an `:admin` one whose sender was demoted, is refused as `:registration_disabled`, like no invitation (#2450, `site_sso_invitation_test.exs`). | `enumeration_site_sso_test.exs` | Server logs; `register_with_sso` (below). |
| `register_with_sso` | Covered by the site SSO test: the caller has already proved, at the provider, that they hold the address. Under invite-only, an expired or revoked invitation, an `:admin` one whose sender was demoted and a site admin's invitation get the uninvited address's error (#2450, `sso_invitation_test.exs`). | `enumeration_site_sso_test.exs` | Invite-only refusal (below). |
| Passkey options and verify | `options` ignores any identifier and offers no credential list. `verify` answers one 401 and one sentence for an unknown credential, one that fails verification, a regressed counter, a malformed payload and a missing challenge. | `enumeration_passkey_test.exs` | An unknown credential skips signature work (below). |
| API key sign-in | A key that never existed, an expired key and a revoked key are refused with the same status, challenge header and envelope. A key used from outside its own networks (#2494) gets the same status and body as one that never existed. | `enumeration_api_key_test.exs`; `api_key_networks_test.exs` | None. A key is a random secret, not an address. |
| JSON:API, GraphQL, MCP reads | `User` is not a JSON:API resource, a GraphQL type or an MCP tool. A filter or sort through the content's `author` relationship (`filter[author][email]`, `sort=author.email`, an MCP `author.email` filter) answers an anonymous reader, a viewer and an editor the same for a registered and an unregistered address. An admin control proves the question is answerable, so the empty result comes from the read policy. | `enumeration_api_reads_test.exs` | None. |
| REST and author routes | No route serves accounts by name, address or slug outside the console and the sign-in flow. WebFinger answers a registered and an unregistered `acct:` handle with the same 404. A published post by a known account carries no address on HTML, feeds or the JSON:API. | `enumeration_author_routes_test.exs` | None. |
| Site invitation link (`/auth/invite/:invite_token`, #2135) | A made-up, expired, revoked and used token open the same page, "This invitation is no longer valid", on the dead render and the connected one. A token is mailed only to the address it names. | `enumeration_invitation_test.exs` | An admin-tier invitation whose sender lost the role gets the same page. |
| Admin lookups (`get_user_by_email`, `list_users`, `get_user`, admin password reset, add-or-invite) | Any actor but an admin, or none, finds nothing for a registered address and for an unregistered one alike; the admin-only reset and add-or-invite (#2135) refuse a non-admin before they look at the account. | `accounts/enumeration_lookups_test.exs` | Admin-only oracles (below). |
| Sign-in unlock (`/sign-in/unlock`, `/auth/unlock/:unlock_token`, #2250) | An unknown address, a known one that is not paused, a paused one, a paused one whose unlock-mail budget is spent and an erased one get the same page and the same sentence. The request hands the address to a background task before anything is looked up, so the request process does the same work for each. The sign-in page shows the same "Paused after too many attempts?" link to everyone, paused or not. The link's page is the same for a real and a made-up token, and every refused redeem renders one page (`422`), except `unavailable` (#2511): a `503` with `Retry-After: 60` that shows the button again. Only a token whose signature verifies, that is stored and unrevoked, unexpired, minted for this site and for the account's current address reaches it, so it tells the holder nothing the mail did not. | `enumeration_unlock_test.exs` (the request); `accounts/sign_in_unlock_async_test.exs` (equal work on the request process); `controllers/sign_in_unlock_controller_test.exs` (the link's page, the sign-in page); `accounts/sign_in_unlock_test.exs` (`unavailable` leaves the link unspent) | Owner-only mail (below). |
| Headless recovery request (`POST /api/auth/recovery`, #2511) | For each `kind` (`password_reset`, `magic_link`, `sign_in_unlock`), an unknown address, a known one, a paused one, an erased one and one held after a restore get the same `202` `{"status": "accepted"}`. The request hands off before any lookup: the unlock kind through `SignInUnlock`'s supervisor, the other two in a task under `KilnCMS.Accounts.RecoveryRequest.TaskSupervisor`. A `422` (`missing_parameters`, `invalid_kind`) depends only on the input. | `enumeration_recovery_api_test.exs` | Owner-only mail (below). |

### What registration does now

`KilnCMS.Accounts.Changes.RefuseExistingAddress` runs on
`:register_with_password` **after** the password is hashed, so a known address
pays for bcrypt like a new one. If the address already has an account the
action fails with `KilnCMS.Accounts.Errors.AlreadyRegistered` and creates no
row. `KilnCMSWeb.AuthRegisterForm` and `KilnCMSWeb.AuthController` recognize
that error and answer exactly as they answer a success. The owner is mailed
"Someone tried to create a (site name) account with your address" by
`KilnCMS.Accounts.User.Senders.SendRegistrationNotice`. It carries no token,
only links to the sign-in and reset pages. The mail is budgeted per address by
`AccountThrottle` (`mail:registration_notice`, 5 per hour, the same budget as
reset and magic-link mail) and is dropped silently once spent.

### Residuals

- **Owner-only mail side channel.** A known address receives a reset, magic-link,
  registration-notice or sign-in unlock mail that a stranger's does not. The requester never
  sees it; the owner does. The per-address mail budget bounds how much
  of it anyone can cause.
- **Reset and magic-link request time is not equalised** on the browser forms.
  A known address mints a token, inserts it and enqueues an Oban job; an
  unknown address performs only a read. The response is identical, the work
  is not. The headless `POST /api/auth/recovery` (#2511) does that work in a
  task after answering, so its response time does not depend on it. Mail goes on the `mail`
  queue and is never sent inline, so the SMTP round trip is on neither path.
- **Concurrent registration race.** Two simultaneous registrations of the same
  new address can both pass the lookup; the loser may then see the
  `:unique_email` identity's "has already been taken".
- **Admin-only oracles, accepted by decision.** The team page's "Add or
  invite" form says "Member added to this site." for an address with a
  confirmed account and "Invitation sent to (address)." for any other (#2135),
  the accounts console
  searches by address, and the editor comment `author_label` falls back to an
  address when the author has no name. All three are for people who may see
  accounts anyway. `enumeration_lookups_test.exs` pins that the underlying
  resource calls give nobody else the same answer.
- **Sign-in lockout owner mail.** When attempts start being refused, the account
  owner is mailed once per window. A stranger sees the same refusal for a known
  and an unknown address.
- **Site SSO refusal reasons in server logs.** The browser gets one sentence;
  the logs still distinguish why a sign-in was refused.
- **`register_with_sso` under invite-only.** The refusal is visible only to
  someone who controls the address at the identity provider.
- **Newsletter pending address.** An address awaiting confirmation can be mailed
  the confirmation link again, at most once per ten minutes and three times a
  day per site (#2500, `KilnCMS.Newsletter.ConfirmationThrottle`), and at most
  five times a day across every site of the deployment
  (`KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY`). Within that budget a stranger can
  still cause the mail. The budget is keyed on the mailbox
  (`KilnCMS.Mail.canonical_mailbox/1`): case, `+tag`, a trailing dot and, on
  `gmail.com` and `googlemail.com`, dots in the local part are folded, and
  `googlemail.com` counts as `gmail.com`. Other aliases (another domain for the
  same mailbox, a provider's own alias scheme) each get their own budget.
  Spending the budget withholds later mails from the owner for up to a day,
  and five sign-ups for one address on any sites withhold its confirmations on
  every site for the rest of the day; the link in an earlier mail still
  confirms unless the row was deleted since. Past the per-address budget,
  confirmations count against hourly ceilings per site (300) and per
  deployment (10,000) (`KilnCMS.Mail.AnonymousCeiling`). A full ceiling
  withholds every confirmation it covers, legitimate ones included, until the
  clock hour turns, and the deployment's pool is shared by every site. A refund
  goes to the window current when it is made. A withheld mail changes nothing
  the visitor sees, and every sign-up is charged the same whatever the row's
  status, so how long a request takes can vary with the address's recent
  sign-up count but never with whether it is pending, confirmed or
  unsubscribed.
- **Passkey unknown credential.** An unknown credential skips the signature
  check a known one pays for. The credential id is a random value held by the
  authenticator, not an address a stranger can guess.
- **Timing was never measured by wall clock.** The tests assert that equal
  *work* ran (one bcrypt check on each side, via `Bcrypt.no_user_verify/1` and
  `Bcrypt.verify_pass/2`), not that equal time passed.

## Residual risks

Known and accepted, in rough order of how much they should worry an operator.
Each is a deliberate trade-off, not an oversight — but each is worth revisiting.

**1.0 review (#1535).** Each item below ends with its 1.0 verdict: *still
accepted at 1.0*, *fix before 1.0*, or *fix after 1.0*, with the reason and the
code it was checked against on `main` (v0.10.0). The maintainer accepted every
verdict on 2026-09-26; item 3 was already settled by roadmap decision 4. Each
*fix before 1.0* has an issue on the v0.12.0 milestone. Items keep their numbers
because other files cite them by number.

1. ~~**Form embeds default to `frame-ancestors *`.**~~ **Closed in #562.**
   `EMBED_ORIGINS` unset now means same-origin only, so cross-site embedding is
   opt-in, and a malformed value closes the policy rather than widening it.
   `EMBED_ORIGINS=*` restores the old any-site behavior if a deployment
   genuinely wants it. See [forms.md](forms.md#embedding-on-another-site).
   **Remainder, narrowed in #648:** the allowlist can now be set **on the
   form**, and a form's list replaces the deployment's rather than extending it,
   so an entry made for one org reaches no other org's forms. What is *not*
   closed is the default: a form that has not been given a list still inherits
   `EMBED_ORIGINS`, which has no tenant dimension — so on a multi-org instance
   the shared union governs every untouched form. **Narrowed further in
   #1131:** `KilnCMS.CMS.SiteEmbedSettings`, resolved by
   `KilnCMS.Forms.EmbedPolicy`, inserts a per-org default between the form and
   the deployment — `form.embed_origins -> SiteEmbedSettings.embed_origins ->
   EMBED_ORIGINS` — so an org decides once and every untouched form in that
   org inherits it, rather than the deployment-wide union. **The operator
   ceiling, closed in #1133, and on by default for multi-org since #1618.**
   On a single-org deployment an org admin can still open framing — on a
   form, or on the org default — that the operator had left closed; that
   stays deliberate (the operator and the org admin are the same party, and
   the allowlist grants nothing across the tenant boundary). Once a second
   organization exists an unset `EMBED_ORIGINS_LOCKED` turns the cap on by
   itself (the organization-count verdict `TENANT_STRICT_HOST` uses, failing
   closed when the count is unknown); `EMBED_ORIGINS_LOCKED=true` forces it on
   everywhere and `false` keeps it off. With the cap on, `EMBED_ORIGINS`
   becomes the *most* a tenant may open as well as the default: a per-form or
   per-org list may narrow it but every entry must be covered by it, writes outside
   it are refused (naming the entry, never the ceiling), and the served
   header is clamped to it too, so a list saved before the cap cannot keep a
   page wider than the operator now allows (`KilnCMS.Forms.EmbedCeiling`).
   With the cap off nothing changes; with `EMBED_ORIGINS=*` the cap is a
   ceiling of everything; with `EMBED_ORIGINS` unset it is a ceiling of
   nothing. It also gives the operator the switch an org-admin compromise
   used to lack: under the cap, a taken-over admin account cannot re-open the
   overlay-and-harvest surface #562 closed beyond what the operator listed.

   **1.0 verdict (decided, #1535): still accepted at 1.0.** Verified on main:
   the default is same-origin (#562), a form's list resolves form -> org ->
   deployment in `KilnCMS.Forms.EmbedPolicy` (#1131), and the operator ceiling
   is `KilnCMS.Forms.EmbedCeiling` behind `EMBED_ORIGINS_LOCKED`
   (`config/runtime/cross_origin.exs`, #1133). What remains is a stated
   choice: an org admin decides who may frame that org's own forms, which grants
   nothing across the tenant boundary, and an operator who disagrees has a
   switch. Decided alongside #1547: `EMBED_ORIGINS_LOCKED` also defaults on
   once a second organization exists, so on a multi-org install the operator's
   `EMBED_ORIGINS` caps every tenant unless the operator says otherwise
   (#1618).
2. **Passphrase-locked content is weak by construction (#496).** A shared secret
   typed into a public form is not access control in the sense the rest of this
   document uses the phrase: there is no per-reader identity, so no audit trail
   and no way to revoke one reader; the passphrase is chosen by an editor for
   convenience and is therefore short and guessable far more often than a
   password is; anyone who has it can pass it on, and you will not know.

   The mitigations are bounding, not eliminating. Guessing is bounded by a tight
   dedicated rate-limit bucket (`:unlock`, 10/min per IP, separate from `:auth`
   precisely because there is no account to lock out instead). Grants expire in
   12 hours and die the moment the passphrase is rotated, because a grant names
   a fingerprint of the stored hash rather than the document. The stored value
   is a bcrypt hash, excluded from version history so it does not outlive
   rotation. The headless unlock endpoint answers identically for a wrong
   passphrase and for an unlocked document, so it cannot enumerate what is
   locked. (The built-in site's does not need to: a plain GET there already
   shows a lock page or the document.)

   **Audiences remain the real access-control axis**, and the two compose by AND:
   a locked document in a gated audience needs both. Point operators at
   [api.md](api.md#password-protected-content) before they use this for anything
   that would matter if it leaked.

   **1.0 verdict (decided, #1535): still accepted at 1.0.** Nothing here is a
   bug to fix. A shared passphrase is weak by construction, and the item says
   so. The bounds it lists still hold on main: the `:unlock` bucket is 10/min
   per address (`lib/kiln_cms_web/rate_limit.ex:53`), and grants live 12 hours
   (`lib/kiln_cms/cms/content_password.ex:54`) and name a fingerprint of the
   bcrypt hash, so rotating the passphrase kills them. The 1.0 obligation is
   documentation. The pointer to `api.md` already meets it: audiences are the
   access-control axis.

3. **Unknown `Host` headers resolve to the default organization — on a
   single-org deployment.** #563 added the control; since #1547 an unset
   `TENANT_STRICT_HOST` turns it on by itself once a second organization
   exists, on every node and with no restart, so a multi-tenant deployment is
   no longer exposed by default. Since #1662 an explicit
   `TENANT_STRICT_HOST=false` no longer switches it off there either: once a
   second organization exists, unknown hosts are refused whatever the setting
   says, and Kiln logs an **error** — at boot, when the second org is created,
   and on `/editor/system` — that the setting is being ignored. There is no
   escape hatch; a host a multi-org deployment should answer on can be given
   to an organization or redirected to one at the proxy. With the control on, an unresolvable `Host` is
   refused with a bare 404 rather than served the default org, across
   everything the router serves plus LiveView mounts and the GraphQL and
   visual-editing sockets. What remains:
   - A node that misses the create's `Phoenix.PubSub` broadcast (partitioned,
     or mid-boot) stays lenient until its periodic recount, at most **30
     seconds** later (#1654; it was five minutes). The recount is one
     `count(*)` on `organizations` per node every 30 seconds, and stops once
     the node has seen a second organization. `/editor/system` shows the
     window while it is open.
   - If the organizations cannot be counted at all (boot with Postgres down),
     an unset setting fails **closed**: unknown hosts are refused until a
     count succeeds. An explicit `false` stays lenient in that state — #1662
     overrides it only on a count that actually found a second organization.

   Terminating unknown hosts at the proxy is still worth doing as well.

   A host whose lookup could not *run* — Postgres down — is refused too, since
   falling back would reopen exactly this leak on an unrecognized host, but with
   a `503` rather than a `404` (#341): the host may well exist, and the two
   answers must not be conflated. With the control **off** a failed lookup takes
   the same default-org fallback an unmatched host does, so an outage refuses
   nothing that a working database would have served.

   Surfaces outside the control, none of which reads the ambient tenant:
   `Plug.Static` (both mounts, including `/uploads` under the local storage
   adapter — UUID-keyed assets answer on any host, as they would behind a CDN);
   the health probes and the payment-provider webhook, both deliberately exempt
   so the control cannot fail a deployment's own liveness check or silently drop
   billing events. `/ws/collab` was a fourth until #655 wired it through
   `Tenant.fetch_org/1` like the other two sockets.

   A **connected** LiveView mount was outside it in a different way until #654,
   and strict matching would not have closed it: the host was known, just not
   the caller's. `socket.host_uri` is rebuilt from the client's join payload
   rather than from a `Host` header, and `check_origin` admits every subdomain
   of the base host, so a client served one org's page could join naming
   another's and take its `:current_org` — the assign editor LiveViews pass as
   the `tenant:` on authoring writes. `/live` now carries `connect_info: [:uri]`
   like the other three sockets and resolves from the host it connected on,
   refusing a claim that names a different org. Per-org authorization
   (`Scoping.effective_tier/2`, fail-closed on a foreign org) is still what
   authorizes the actions; this makes the assign mean what its callers assume.

   **Two things about the refusal itself** (#659). It is halted above the router
   and so above every rate limiter, which left one uncached organization lookup
   per request; unresolvable hosts are now cached as misses (in a cache of their
   own, so a flood cannot evict published content) rather than bounded by a
   per-IP budget, which could not tell a flood from a legitimate request behind
   the same NAT and so would have refused hosts that exist. And its plain-text
   body is distinguishable
   from the branded HTML 404 a *known* host gets for an unmatched path, so a
   dictionary sweep enumerates configured org slugs and custom domains. That
   second one is accepted rather than closed — the alternatives are showing
   unknown hosts the branded page (the default-org leak this control exists to
   prevent) or degrading every tenant's real 404, to hide names already public
   in DNS and TLS certificates. Terminate unknown hosts at the proxy if your
   tenant list is confidential.

   **That caching fix applies uniformly to all five callers** that resolve a
   tenant (`SetTenant`, the LiveView on_mount hook, and the three sockets —
   all route through `Tenant.fetch_org/1` or `fetch_org_from_connect_info/1`),
   so a *repeated* refusal is cheap everywhere, not just at the plug. What
   remained until #678 was visibility: a flood of *distinct* invented hosts
   still costs a lookup each, on every one of the five, and none of it reached
   an operator. `KilnCMSWeb.TenantRefusalAlert` now fires one aggregated,
   cooldown-limited `Logger.warning` + Sentry alert per surface — tagged
   `:plug`/`:live`/`:gql`/`:bridge`/`:collab` so an alert says *which* surface
   is being flooded — the first time each is refused in a 15-minute window.
   It is deliberately **not** wired into `Tenant.fetch_org/1` itself (that
   would also fire for host-agnostic traffic on its way to being served, and
   for the LiveView on_mount's foreign-claim check, which is driven by the
   client's *claimed* host rather than one that failed to resolve) — each
   caller alerts from its own refusal decision instead.

   The issue also floated rate-limiting `/live/longpoll` specifically at the
   router, alongside the plug's pipeline limiters. That turned out not to be
   available: `use Phoenix.Endpoint` installs `socket_dispatch` as the first
   plug in the endpoint unconditionally, ahead of `SetTenant`, the session
   plug and the router itself, regardless of where a `socket "/path", …`
   declaration sits in the module — so every one of `/live`, `/ws/gql`,
   `/ws/collab` and `/ws/bridge` is dispatched and its connection accepted or
   refused before any router pipeline would run, on every transport including
   longpoll. There is no router-reachable place to put a limiter in front of
   them. Accepted rather than closed: the per-request cost a longpoll flood
   adds beyond the alerting above is one cached-miss lookup and one LiveView
   process spun up and torn down per request, the same bound #677 already
   put on every other caller — real but small, and an operator who sees the
   new alert firing can add a proxy-level limiter on `/live` and `/ws/gql` the
   same way one is already recommended for unknown hosts generally, above.

   The quieter half is closed unconditionally: `Tenant.current_org_id/1` now
   **raises** when the `:current_org` assign is missing rather than reading the
   default org, so a forgotten `SetTenant` plug or `:assign_current_org`
   on_mount fails loudly in test instead of serving the wrong tenant in
   production.

   **1.0 verdict (decided, #1547): fixed.**
   Roadmap decision 4 (2026-09-18) settled this, and #1547 implements it: an
   unset `TENANT_STRICT_HOST` turns on once a second organization exists. The
   2026-09-27 audit closed the two gaps that were left: an explicit `false`
   is no longer honored on a multi-org deployment (#1662, a `### Breaking`
   change in 0.12.0), and a node that missed the broadcast catches up within
   30 seconds rather than five minutes (#1654). The
   sub-residuals stay accepted: the plain-text refusal lets a sweep enumerate
   org slugs, and nothing router-reachable can meter `/live` longpoll. Both are
   documented with a proxy-level remedy.
4. **The OpenAPI spec and Swagger explorer describe the write surface** —
   *closed (#567).* Both were unauthenticated in every environment, production
   included, while GraphQL introspection was already disabled there for the
   same reconnaissance reason. They now follow `config :kiln_cms, :api_docs`:
   on in dev and test, off in a production build, and back on with
   `API_DOCS_ENABLED=true` for an operator publishing a public API. Disabled,
   both answer 404 rather than 403, so the instance is indistinguishable from
   one built without the surface. *Residual:* the gate is a plug on the `:api`
   pipeline that knows the two documentation paths, because the spec is served
   from inside the `AshJsonApiRouter` forward and has no route of its own to
   hang a pipeline on — so a future rename of either path has to be made in
   `KilnCMSWeb.Plugs.ApiDocs` too. A test pins that the content routes it sits
   in front of are unaffected.

   **1.0 verdict (decided, #1535): still accepted at 1.0.** The residual is a
   maintenance hazard, not an exposure, and it is pinned.
   `KilnCMSWeb.Plugs.ApiDocs` hard-codes both paths
   (`lib/kiln_cms_web/plugs/api_docs.ex:78-79`), and
   `test/kiln_cms_web/api_docs_test.exs` and `api_explorer_routes_test.exs`
   cover the gate and the routes behind it. The spec is also committed as
   `docs/api/openapi.json`, so a disabled explorer hides nothing an attacker
   could not read in the repository.
5. **Rate limiting keys on `remote_ip`.** Behind a proxy with `TRUSTED_PROXIES`
   unset, every request shares one bucket — which throttles all clients together
   and makes per-IP limits meaningless. Set `TRUSTED_PROXIES`. **No longer
   silent (#564):** the app logs a warning, once per node, the first time a
   request arrives carrying a forwarding header (`Forwarded`, `X-Forwarded-For`,
   `X-Client-IP` or `X-Real-IP`) while no proxies are trusted. The
   trap itself remains — honoring the header without a trusted-proxy list would
   be worse, since it is spoofable — so this is detection, not a fix.
   **`TRUSTED_PROXIES=none`** states that there is no proxy: headers are still
   never believed, and the warning is not logged. Set behind a proxy by mistake,
   it leaves the trap in place with only the warning about a private or loopback
   peer to show for it.
   **With `TRUSTED_PROXIES` set** the address comes from one header
   (`TRUSTED_PROXY_HEADER`, `X-Forwarded-For` by default), sent by a listed
   peer, read from the right past listed addresses only
   ([ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md)).
   What remains is the operator's part. A proxy that writes a different header
   and passes the named one through lets a client choose its address, and so
   does anything else on a listed address. A client inside a listed range is
   taken for a proxy, so it is refused by address checks and shares the proxy's
   bucket: list the proxies, not the network around them. Kiln warns once per
   node when the header is missing while another one arrives, when it names
   nobody, when two headers disagree and when an unlisted peer sends it (once
   per kind of address). A listed proxy that sends no forwarding header at all
   is silent, because a health check looks the same.
   **On Fly.io, Railway and DigitalOcean App Platform (#1548)**, whose proxies
   publish no address range, `CLIENT_IP_HEADER` reads the proxy's own
   client-address header instead. It is honored only while that platform's
   runtime variables are present, so a copy elsewhere is refused and logged.
   Two gaps remain: another app on the platform's private network reaches Kiln
   without the proxy and can send the header itself, and sockets see only `x-`
   headers, so the `/sign-in` form on Fly and DigitalOcean stays per
   deployment (see `docs/deploy-platforms.md`).

   Two things about `:auth` specifically, both worse for addresses many people
   share (an office NAT, or any deployment in the trap above). **One successful
   browser sign-in now spends three of its forty:** the page GET, the submit
   (#715), and the token-exchange GET the LiveView redirects to on success. A
   failed guess spends one, so the budget bites a legitimate user harder than
   the attacker it is aimed at — roughly thirteen sign-ins per minute per
   address (`:auth` is 40/min since #747, `lib/kiln_cms_web/rate_limit.ex`).
   And **the refusal reads as a wrong password**, deliberately: it is the same
   generic `AuthenticationFailed` a bad credential produces, with no 429 and no
   `Retry-After`, because distinguishing it would tell an attacker exactly when
   their window rolls. The cost is that a throttled user is told the wrong
   thing. Both are accepted rather than closed; a per-address `:auth` limit that
   is generous enough never to inconvenience a shared egress is not a limit.
   `TRUSTED_PROXIES` is what makes the buckets per-*client* and is the real
   remedy on any deployment behind a proxy.

   **1.0 verdict (decided, #1535): still accepted at 1.0 (correct the
   arithmetic).** Detection is in `KilnCMSWeb.Plugs.ClientIp`
   (`warn_once_if_forwarded/1` in `lib/kiln_cms_web/plugs/client_ip.ex`, a once-per-node warning that
   names the fix). Honouring forwarding headers without a trusted list would be
   the worse bug. The arithmetic had drifted: #747 doubled `:auth` to 40/min
   (`lib/kiln_cms_web/rate_limit.ex:28`), so a successful browser sign-in
   spends three of forty, not three of twenty — about thirteen sign-ins per
   minute per address, not six. The paragraph above now says so (#1614). The
   trade itself stays.
6. **Preview tokens bypass authorization — the signed token is the grant.**
   A preview link reads its one record with `authorize?: false`: the caller is
   anonymous, and the `Phoenix.Token` signature `PreviewToken.verify/1` checks
   is the whole authorization. It is **not** tenant-less (#1309): the token
   carries the minting org's `org_id`, every redeemer refuses it on any other
   org's host and reads with that `tenant:`, and a token that names no org is
   refused outright. Validity and expiry are the control; what remains is that
   an issued link cannot be revoked before it lapses.

   **1.0 verdict (decided, #1535): still accepted at 1.0 (rewrite the item).**
   The item is out of date. #1309 closed the tenant half. Every redeemer pins
   the token's `org_id` to the serving org and then reads with `tenant: org_id`:
   `PreviewController`
   (`lib/kiln_cms_web/controllers/preview_controller.ex:23,45`),
   `TokenPreviewLive` (`lib/kiln_cms_web/live/token_preview_live.ex:33`), the
   visual-editing read
   (`lib/kiln_cms_web/controllers/visual_editing_controller.ex:117`) and
   `BridgeSocket` (`authorize_token/4` in `lib/kiln_cms_web/channels/bridge_socket.ex`).
   `PreviewToken.verify/1` also refuses an older token that names no org
   (`lib/kiln_cms/cms/preview_token.ex:159-168`). What is left is the design
   itself. The read uses `authorize?: false` because the signed token is the
   grant. The token is bound to one record, lives 15 minutes
   (`preview_token.ex:42`) and is metered by `:preview` at 30/min. It cannot be
   revoked short of rotating `SECRET_KEY_BASE`. That is an acceptable 1.0 shape
   for a short-lived bearer link; the item's first paragraph was rewritten to
   say so instead of "no tenant" (#1614).
7. ~~**Four resources are world-readable by policy.**~~ **Closed in #565.**
   `Firing.PublishedArtifact`, `Firing.ReferenceEdge`, `CMS.FormField` and
   `Search.BlockEmbedding` no longer declare `authorize_if always()` on reads:

   - `PublishedArtifact` — the one that mattered, because it holds *rendered*
     bodies and #337 Phase 2 made gated content *paid* rather than merely
     restricted. Its read now runs `Firing.Checks.DocumentReadable`, which
     re-reads the source document under the caller's own authorization, so the
     audience axis holds at the artifact tier too. It was never exploitable over
     HTTP (every path resolved the record through the audience-gated
     `Firing.Delivery.published/4` first); what is closed is the *future*
     internal caller that would have read one without that resolution.
   - `ReferenceEdge`, `BlockEmbedding` — enumeration surfaces (the link graph
     including draft sources; `ancestor_context` block text from every indexed
     document), now editor-and-up.
   - `FormField` — reads now filter on `form.active == true`, mirroring the
     parent `Form`'s visibility instead of relying on it being enforced
     elsewhere.

   Delivery, the re-fire wave, the indexer and form rendering were unaffected
   because they read as the system (`authorize?: false`). See
   [`policy-matrix.md`](policy-matrix.md) for the resulting grants.

   **1.0 verdict (decided, #1535): nothing to decide (closed).** Closed in #565
   and re-checked on main. `PublishedArtifact` reads through
   `Firing.Checks.DocumentReadable`
   (`lib/kiln_cms/firing/published_artifact.ex:103`), and the only `authorize_if
   always()` left among the four resources is `FormField`'s org-admin bypass. It
   keeps its place in the list because later items are cited by number.
8. ~~**Unauthenticated GraphQL runs with `actor: nil` *and* `tenant: nil`.**~~
   **Closed in #1614** — the premise had been stale for a while; #1614 is the
   proof. An anonymous query runs with `actor: nil`, so the read policies decide
   what is visible (published, public-audience rows only), but it does **not**
   run with `tenant: nil`. `KilnCMSWeb.Plugs.SetTenant` resolves the org from
   the `Host` in the endpoint (`lib/kiln_cms_web/endpoint.ex:187`) and sets it
   as the Ash tenant on every HTTP request
   (`lib/kiln_cms_web/plugs/set_tenant.ex:223`); `AshGraphql.Plug` copies it
   into the Absinthe context for `/gql` (`lib/kiln_cms_web/router.ex:78`), and
   the hand-written `menu` and `contentAsOf` resolvers read it from there.
   `/ws/gql` resolves its own from the connect URI
   (`lib/kiln_cms_web/graphql_socket.ex:46`), and `:strict_tenancy`
   (`config/config.exs:573`) makes a tenant-less read fail closed rather than
   span orgs.

   `test/kiln_cms_web/graphql_cross_org_test.exs` pins it over HTTP. With two
   orgs publishing under the same slugs, every anonymous-readable root field —
   the `published*` lists, the `*BySlug` and `*Translations` lookups, a lookup
   by id through `filter`, the `search*` and `autocomplete*` fields,
   `categories`/`tags`/`tagGroups` and their `*BySlug`, `menu` and
   `contentAsOf` — finds each org's content on its own host (the positive
   control) and none of org A's on org B's host; a shared slug on B's host
   answers with B's record. The anonymous GET cache (#1571) cannot carry an
   answer across: A's ETag presented on B's host gets B's full body and B's
   surrogate keys, never a `304`. And a `Host` that names no org is refused
   with a `404` once a second org exists (#1547), or served the default org's
   site — none of A's — where strict matching is forced off (residual 3).
   Mutation-checked: dropping the tenant `SetTenant` hands to Ash fails 28 of
   the 31 root-field cases on B's host — 23 show org A's content, and the five
   single lookups on a slug both orgs use find two rows and error — and
   making the `menu` and `contentAsOf` resolvers ignore the context's tenant
   fails their positive controls. The `semanticSearch*` fields are not
   covered: they need the opt-in ML build, and read through the same
   tenant-scoped actions.

   **1.0 verdict (decided, #1535 → #1614): fix before 1.0 — done (closed).**
   No code changed; the tests are the fix. It keeps its place in the list
   because later items are cited by number.
9. **A block field policy could be cleared by omission** — *closed for the
   reported case (#566).* `EnforceBlockFieldPolicy` stopped an editor *setting*
   an admin-only block field, but a headless client that submitted a block tree
   without ids and omitted the field got the declared default, silently
   clearing an admin-set value. A **wholly id-less** tree that omits such a
   field is now refused when any stored block of that type holds a non-default
   value for it, with a message naming the remedy (send the ids).

   The rule only ever refuses: it never permits a write that used to fail and
   never writes a value nobody submitted. Both alternatives considered were
   worse — pairing id-less blocks by position looks like identity and is not
   (it hands the featured slot to whatever new content lands there, and refuses
   an editor merely inserting a block above a featured one), and carrying the
   value forward silently writes something the client never sent.

   Nested `columns` children are covered too (#774): the whole tree's multiset
   of role-restricted non-default nested values must be identical before and
   after, so a non-admin can neither introduce one nor drop one by omission, but
   may resubmit a column holding an admin-set value unchanged — which the old
   per-child default rule refused outright.

   That comparison is only sound if it sees a value exactly where a reader
   would. It used to *search* the submitted term for maps carrying a `"blocks"`
   key, which is a guess about where children live, and a guess is defeatable:
   `{:array, :map}` fields carry no schema, so a whole child list could be
   parked under any key — `%{"blocks" => [real], "trash" => [%{"blocks" =>
   [parked]}]}`, or inside `gallery.images` with no `columns` block present at
   all — and the parked copy was counted while nothing rendered it, offsetting
   the removal of a real one. The traversal now **asks the block** for its
   children (`Columns.child_maps/1`), so it reads the same positions the
   renderer does (#956). A block type that nests children and does not declare
   them is invisible to this check, which is the cost of mirroring rather than
   guessing — and strictly better than a guess that failed open silently, for
   content no reader ever sees.

   A multiset preserves the *count* of admin-set values, not their *binding*, so
   on its own it allowed a **re-target** — clearing the value on one child and
   setting it on another of the same type in one write. That is **narrowed, not
   closed** (#865).

   The content editor stamps each nested child an `"id"` for its own
   bookkeeping, and the key survives into storage. Where those ids exist the
   check binds each admin-set value to the child holding it: a child returning
   under a known id must return with that id's value, and a child that *held* a
   restricted non-default value must return under the same id still holding it.
   Separately and unconditionally, an id that names **two** children in one
   submission is refused — without that the two collapse when indexed, the last
   wins, and a decoy sharing the real child's id satisfies the binding while the
   rendered content quietly loses the value.

   The binding is **required, not gated** (#954). It used to apply only when
   the client demonstrably round-tripped ids, because ids were unreadable —
   `blocks` is not `public?` and GraphQL carries `hide_inputs: [:blocks]`, so
   demanding an id back named a remedy most callers could not perform, and a
   caller willing to drop every id was quietly downgraded to the count-only
   multiset, where the re-target survived. Every caller can now read them: the
   public `block_ids` calculation projects the tree to `_id`/`_type` only —
   nested children in the positions they render, **no field values**, so the
   non-`public?` `blocks` boundary is untouched — on any policy-scoped read.
   Drafts are therefore editor-scoped by the row read policy; on published rows
   the fired `:json` artifact already names each block's id `_id`, nested
   children included, and the write path accepts that spelling (#990). An
   id-less submission against an identified stored tree is refused with the
   surface named in the error.

   Two deliberate carve-outs, both keyed on what is stored rather than on who
   is asking: a `restore_version` fold that carries no ids is exempt (the tree
   is our own history, vetted by this same policy when written, and versions
   captured before the editor stamped children fold back id-less by
   construction — no surface can ever hand those ids back; a restore that does
   carry ids keeps the binding like any other write). And a stored tree whose
   children carry no ids binds nothing, so it is governed by the multiset
   exactly as before rather than bricked by a demand for ids never stored.

   *Residual:* that second carve-out — a restricted value stored on an
   **id-less child** (a page authored by an id-less headless admin client; the
   editor always stamps) can still be re-targeted until an id-stamping save
   gives the document identity, and an id-less `restore_version` replays
   whichever vetted placement history holds. Both are bounded by the multiset:
   the count can never change.

   *Residual, all about **which block an id names** rather than what a field may
   hold:* an editor can still reuse the id of another block **of the same type**
   to move an admin-set field off the block that had it, and an empty
   `block_tree` deletes the block outright. Both predate this and need the write
   path to verify a submitted id belongs to the block it claims. The same is
   true of nested children: ids there are client-supplied, so relabelling which
   child an id names is believed, and only the two-children-one-id case is
   decidable without an ownership check.

   **1.0 verdict (decided, #1535): fix after 1.0.** Verified unchanged on main
   (`lib/kiln_cms/cms/changes/enforce_block_field_policy.ex:140-153`). What
   remains needs an editor who may already write that document in that org. Such
   an editor can move or drop an admin-set block field by relabelling ids, or
   re-target a value stored on an id-less child. The multiset bounds the count,
   and nothing crosses a tenant or an audience, so this is integrity within an
   editor's own grant, not confidentiality. Closing it needs a new primitive:
   server-verified block identity on the write path. That is a design change to
   the block tree, too large for the contract-freeze window, and better done
   after the legacy block shape is retired (#1537).
10. ~~**Per-account throttling is per node, in memory, and keyed on
   attacker-chosen strings.**~~ **Closed in #1619.** `AccountThrottle` (#478)
   used to hold its budgets in ETS, as `KilnCMSWeb.RateLimit` held `:auth`, so a
   restart forgave every accumulated attempt and N nodes gave an attacker N
   budgets. Every `AccountThrottle` budget (sign-in, second factor, the mail and
   alert budgets) and the credential buckets of `KilnCMSWeb.RateLimit`
   (`:auth`, `:register`, `:unlock`) now count in one Postgres table,
   `throttle_counters`, through `KilnCMS.Accounts.ThrottleStore`. The item's own
   constraints still hold:
   - **Nothing on the user row.** A counter row is keyed on a digest of the
     budget's key and names no account, so a guess is not a write to a row the
     attacker chooses, and an address with no account counts exactly like one
     with an account.
   - **Not reversible from a copy of the database (#3501).** The digest is an
     HMAC-SHA256 under a key derived from `SECRET_KEY_BASE` with a label of
     its own (`KilnCMS.Keys.ClientDigest`), not a plain SHA-256. Keys come
     from small spaces (an IPv4 address, a site and an address, a SHA-256 of
     an email), so a plain hash in a `pg_dump`, a backup or an unscrubbed
     staging clone named every row to anyone who hashed the candidates. The
     secret is the same on every node, so the budget stays one per key
     cluster-wide; it is never written to the database; and deriving it needs
     no database, so the node-local fallback below keys its entries the same
     way. To someone holding the secret a row is still a pseudonym a guessed
     key can be tested against. [ADR 0096](decisions/0096-client-keys-are-hmacd-under-a-key-derived-from-secret-key-base.md)
     records the choice.
   - **The digest changes split or reset budgets, once.** A rolling deploy
     onto the release that introduced the HMAC, and a rolling
     rotation of `SECRET_KEY_BASE`, run nodes that put one key on two rows,
     and neither side sees the other's count. Every budget here (sign-in, the
     second factor, the mail and alert budgets, passkey registration, the
     credential `RateLimit` buckets, the challenge gate, the scanner guard)
     then admits up to twice its limit per window for the windows the mixed
     period covers: up to 20 more password guesses per account per 15-minute
     window, and about 10 rather than 5 mails an hour. A fixed window already
     admits twice its budget across a boundary, so the bound is of the same
     kind; it ends one window of the longest budget (six hours) after the
     last node on the old digest stops. An attacker collects it by retrying
     through refusals, without having to notice the deploy. Two weaker
     effects come with it: an alert window may send one duplicate mail, and
     the failed-sign-in alert tally may undercount for one window, so a
     threshold alert can fire late or not at all. That is a detective
     control, not a budget. A pause one side recorded is not seen by the
     other. A single node restarted onto the new digest, or a hard-cutover
     rotation, instead starts every budget, tally and active sign-in pause
     again once. `PREVIOUS_SECRET_KEY_BASE` is not read here, so there is
     no read window to soften either.
   - **Bounded and expiring.** Whatever was submitted, a key is stored as 32
     bytes. A row lives for its window (one minute to six hours) plus at most
     five minutes, when an Oban cron job deletes closed windows in bounded
     batches. The table therefore holds about *(distinct keys charged per
     window) × (windows alive)*. Each sign-in attempt also costs the server a
     bcrypt verification (a refusal burns a simulated one), so sign-in rows
     appear no faster than the cluster can hash. Mail-budget rows are bounded
     per source address by the `:auth` bucket in front of them. A row costs about
     160 bytes with its indexes (measured: 100,000 rows in 16 MB), so a million
     live keys is roughly 160 MB, and each one is gone within its window.
   - **Atomic.** One `INSERT … ON CONFLICT DO UPDATE … RETURNING count` per
     charge, so a simultaneous burst from every node admits exactly the budget
     (`test/kiln_cms/accounts/throttle_store_test.exs` proves it with two `:peer`
     nodes). Windows are aligned to the database clock, so node clock skew does
     not split a window across rows.

   *Cost, measured* (Postgres 17 on Apple silicon, local socket): one upsert is
   p50 0.34 ms / p99 1.1 ms sequentially, and p50 1.1 ms / p99 5.4 ms with
   sixteen concurrent writers on a single key (the one-account attack shape),
   against 208 ms for the bcrypt verification the same attempt already pays.
   An `UNLOGGED` table measured p99 1.45 ms on that hot key and was **not**
   adopted: it is truncated after a Postgres crash and empty after a failover,
   which would bring back the "restart forgives everything" half of this item.
   A cluster-replicated in-memory counter (`:pg`/PubSub, or a Hammer backend)
   was rejected because a partition would still grant each side a full budget,
   and a full-cluster restart would still forgive everything. A local fast path
   with a shared check near the limit was rejected because the measured cost
   left nothing to optimise. Redis and Dragonfly stay out, per D1/D2.

   *Fail direction.* When the database cannot answer (the table missing during
   a rolling deploy, a lock or pool timeout), a budget is counted on the node
   in ETS instead. That is the pre-#1619 bound, never a weaker one. Failing
   open would allow unbounded guessing while only the counter is broken.
   Failing closed would let anyone who can slow one query lock every account
   out of sign-in. The fallback is logged at `:error`, at most once a minute
   per node.

   *What remains:* an attacker who spends a victim's mail budget still delays
   that victim's own reset mail until the window rolls, and every such
   suppression is still logged. That residual is unchanged, and it now holds
   cluster-wide rather than per node.

    **1.0 verdict (decided, #1535 → #1619): fix before 1.0. Fixed in #1619.**
    `AccountThrottle` and the credential `KilnCMSWeb.RateLimit` buckets now
    charge `KilnCMS.Accounts.ThrottleStore`
    (`lib/kiln_cms/accounts/throttle_store.ex`). The flood-ceiling buckets
    (`:api`, `:delivery`, `:gql`, …) stay per node on purpose: over-admitting a
    flood ceiling by the node count costs capacity, not a secret.
11. **The `:browser` pipeline is not rate-limited**, so `/`, `/developers`, all
    `/editor/**` LiveView mounts, and the account/governance export endpoints
    are unthrottled. They are session-gated (except the first two), so this is
    an availability rather than a confidentiality concern.

    The `/live` socket is unthrottled in the same way, and more broadly: it has
    no limiter on joins or on events at all. The one thing that used to make
    that a *confidentiality* concern is closed — the sign-in submit is a
    LiveView event, and #715 charges it the `:auth` bucket on the action rather
    than at a plug it never passes, so brute force over the socket is bounded
    per address exactly as the HTTP form is. What remains is volume: joins are
    uncounted, so a caller replaying a scraped session token pays nothing per
    attempt. A *malformed* join — one whose `"url"` is present but not a binary
    — is worse than uncounted: it function-clauses before any mount hook, ahead
    of the channel's `try/rescue`, so it is a crash rather than the clean 404 a
    url-less probe gets. #700 stops that reaching the error tracker
    (`KilnCMS.SentryFilter` drops exactly that one function's
    `FunctionClauseError` at one arity, leaving the local report intact). Sizing
    it honestly: Sentry.Dedupe already collapsed the flood to roughly one
    event, so what this removes is a caller's ability to *plant* a real-looking
    issue at will, not a quota burn. The join itself is still free, and the
    Sentry logger handler's own `:rate_limiting` option — which would bound any
    crash shape rather than one named function — is available and unset.
    **Narrower than it sounds:** #678 closed the *tenant-refusal* half of
    "`/live` is unthrottled" — a flood of unresolvable hosts now alerts (see
    item 3 above) — but a flood of *valid*, successfully-resolving joins is
    still free and still uncounted. That's this item's actual gap, and it
    remains open; tracked in #1183.
    **Narrowed by #1183:** `/live` **root joins** are now charged per client
    address (`KilnCMSWeb.LiveJoinBudget`, the `:live_join` bucket in
    `KilnCMSWeb.RateLimit`, 300/minute by default). It is an `on_mount` hook on
    every Kiln LiveView *module* — ahead of `LiveRouteGuard`, so a url-less
    join is charged before it is refused — and only a connected root mount
    pays: the dead render is an HTTP request, a nested child was covered by
    its parent's join, and patch/navigate inside a `live_session` does not
    remount. Over budget, the join raises a 429 before `mount/3`, which the
    channel turns into a `reload` reply and a stopped process (no mount, no
    render); the JS client backs off with jitter.
    **Narrowed by #1305:** frames on an established **`/ws/collab`**
    connection are now charged, per *account* rather than per address or per
    connection (`KilnCMSWeb.SocketEventBudget`, the `:collab_event` bucket,
    6,000/minute per actor by default). Every `handle_in/3` — update,
    awareness, and the ignored rest — and the `join/3` that opened the channel
    spend the same budget, keyed on the actor the socket authenticated as, so
    a reconnect, a second tab or a second room does not mint a fresh budget
    and a flooder is bounded per credential; a join over budget is refused
    before its authorization reads. Per account because legitimate
    collaboration *is* a high-frequency stream and one office NAT holds many
    editors (address), and because a fresh websocket is the cheapest thing a
    flooder has and the honest recovery from a refusal is itself a reconnect
    (connection). Over it, the **connection is closed** — not the channel: a
    `{:shutdown, _}` stop is `phx_close`, which `phoenix.js` treats as a
    finished leave and never rejoins — so the client reconnects on a backoff,
    its rejoins are refused until the window turns, and on the join that
    succeeds it pushes back the local ops the room is missing (a Yjs
    state-vector diff in `assets/js/collab.js`), so nothing typed meanwhile is
    lost. Two things on the client are part of the control: awareness pushes
    are coalesced to ~10/s (without that a mouse-drag selection emitted at the
    browser's event rate and one long drag could reach the ceiling alone),
    and an `"over budget"` join refusal is treated as transient rather than
    seeding the document as the first peer. `awareness_request` — the one
    frame that makes every *peer* send a frame — is relayed at most once per
    ten seconds per channel, so one seat cannot spend the room's budgets
    through it. What this bounds is the per-frame work: the `DocServer` apply
    and room fan-out per update, and the full re-authorization (three DB
    reads) every `SocketReauth.update_floor/0` of them.

    **Narrowed further, the `/ws/*` half:** `/ws/gql`, `/ws/bridge` and
    `/ws/collab` **connects** are now charged the same way, per client address,
    each against its own bucket (`KilnCMSWeb.SocketJoinBudget`; `:gql_join`,
    `:bridge_join`, `:collab_join` in `KilnCMSWeb.RateLimit`, 300/minute by
    default each — three buckets rather than one shared, so a flood against
    `/ws/gql`, the one of the three anonymous by default, cannot spend a budget
    a signed-in editor's `/ws/collab` session then pays for from the same
    office NAT). Charged first in each socket's own `connect/1,2,3`, ahead of
    tenant/token/auth resolution, the same ordering `LiveJoinBudget` uses and
    for the same reason: a connect this deployment is about to refuse anyway
    still cost a handshake. A refused connect returns `:error` — there is no
    4xx-during-mount shape to raise here, so the client's own reconnect logic
    backs off and retries, the same as any other refused socket connect.

    **Narrowed further, `/ws/gql` documents:** each document a client sends
    over an open `/ws/gql` connection (a query, a mutation or a subscription)
    is now charged to `:gql`, the bucket `/gql` requests are charged to, under
    the address the connect was charged under
    (`KilnCMSWeb.GraphqlLimits.SocketDocumentBudget`, the first phase of the
    socket's document pipeline). One bucket for both transports, so moving
    from `/gql` to the socket gains a client nothing. Per address, not per
    actor as `/ws/collab` frames are: documents are not a per-keystroke
    stream, the per-address size `/gql` already has fits them, and an
    anonymous socket, where the gap was, has no actor. A subscription's pushes
    are not charged. They re-run the phases Absinthe.Phase.Init recorded when
    the client subscribed, and the budget runs before Init. Over budget, the
    document is answered with a GraphQL error (`too_many_requests`, with
    `retry_after` in seconds) before it is parsed, and the connection and its
    subscriptions stay up. Each document is also held to the complexity, depth
    and token limits `/gql` has (`KilnCMSWeb.GraphqlLimits`).

    Still uncounted, and still this item's remaining gap: events on
    `/live` (no lifecycle hook runs before every `handle_event/3`; the sign-in
    submit stays the one charged case, #715). `/ws/gql`'s `unsubscribe` frames
    are not charged either; each removes one registry entry and runs no
    document. `/ws/collab` frames and `/ws/gql` documents are the event
    surfaces counted so far (above); `/live` events remain the harder problem
    #1305 described (no single choke point, no obvious per-event cost model).

    **1.0 verdict (decided, #1535): fix after 1.0.** Every path this item
    called a confidentiality concern is now closed or metered.
    `KilnCMSWeb.LiveJoinBudget` meters `/live` root joins,
    `KilnCMSWeb.SocketJoinBudget` meters `/ws/*` connects, `SocketEventBudget`
    meters `/ws/collab` frames, `GraphqlLimits.SocketDocumentBudget` meters
    `/ws/gql` documents, and the sign-in submit is charged (#715). What is left
    is volume: `/live` events after a join, and the unmetered `:browser`
    pipeline (`lib/kiln_cms_web/router.ex:81-90`). Both sit behind a session for
    everything except `/` and `/developers`. One correction for whoever takes
    this on: the item says no lifecycle hook runs before every `handle_event/3`.
    In fact `attach_hook(socket, name, :handle_event, fun)` does exactly that
    for a LiveView's own events, and the codebase already uses it
    (`lib/kiln_cms_web/nav_preset.ex:30`). Only LiveComponent events bypass it,
    so a per-actor event budget is feasible, just not free. A cheap companion
    could land at any time: the Sentry logger handler's `:rate_limiting` option
    is still unset (`lib/kiln_cms/application.ex:333-335`).
12. ~~**Periodic CSP re-review** as the editor adds third-party assets.~~
    **Closed by #1615 (the 1.0 review, from #1535's verdict): the reviewed
    policy is recorded here, and a change to it is a change to this item.**
    The console and public site are served, per request, with:

    | Directive | 1.0 value | Why |
    |---|---|---|
    | `script-src` | `'self' 'nonce-…'` | Per-request nonce (`put_browser_csp`). A site's code injection adds its listed origins and the `'sha256-…'` of its inline snippets, on delivery pages only. |
    | `default-src` | `'self'` | |
    | `connect-src` | `'self'` | Was `'self' ws: wss:`. Every socket Kiln's pages open (`/live` and its longpoll, `/ws/collab`, `/ws/gql`) is same-origin, and CSP3 matches `'self'` to `ws:`/`wss:` on the page's own host and port. No Kiln browser code connects cross-origin: uploads ride the LiveView channel, the presigned-upload API is for API clients, oEmbed and Unsplash resolve server-side, and `bridge.js` runs on the external front end under its own policy. Code injection adds a site's listed origins, `wss://` included (only this directive accepts one). |
    | `style-src` | `'self' 'unsafe-inline'` | **Kept.** Templates and blocks use inline `style=` attributes (focal points, column widths, chart bars), which cannot carry a nonce, and the brand tokens and custom CSS are `<style>` elements. Without script, injected CSS can restyle a page but can only fetch from the origins `img-src` and `font-src` already trust. |
    | `img-src` | `'self' data: blob:` + runtime | **Kept.** Widened by `CSP_IMG_SRC` (operator), Unsplash's thumbnail host while that integration is on, the enabled oEmbed providers' fixed thumbnail CDNs (#489), the site's own storage-profile origins (`Plugs.SiteStorageCsp`, #1559), and code injection's image list. |
    | `media-src` | `'self' blob:` + runtime | **Kept.** `CSP_IMG_SRC` (#494) and the site's own storage origins; not the thumbnail hosts. |
    | `font-src` | `'self' data:` | |
    | `frame-src` | `'self'` YouTube, Vimeo players | |
    | `object-src` / `base-uri` | `'none'` / `'self'` | |
    | `frame-ancestors` / `form-action` | `'self'` / `'self'` | Form embeds serve their own policy (`KilnCMSWeb.Embed`). |

    `test/kiln_cms_web/csp_connect_src_test.exs` asserts the served
    `connect-src` exactly, and `e2e/tests/csp.spec.js` loads the console, an
    editor, the media library, a public page and the same page on a second host
    name with no CSP violation, then shows a socket to another origin is
    refused. *Residual:* `CSP_IMG_SRC` is operator input split on whitespace
    and trusted as written; everything a tenant supplies passes
    `KilnCMS.CMS.Validations.CspOrigins` or `SiteProfiles.csp_origins/1`,
    which admit only scheme, host and port.
13. ~~**Secrets rotation runbook** (DB URL, `SECRET_KEY_BASE`,
    `TOKEN_SIGNING_SECRET`, S3 keys) is not written down.~~ **Closed by
    #1304:** [`secrets-rotation.md`](secrets-rotation.md) is the per-secret
    procedure, verified against what the code does rather than what would be
    reasonable. ~~Rotating `SECRET_KEY_BASE` permanently orphans the
    vault-encrypted columns, and the ActivityPub actor key cannot be
    re-keyed.~~ **Closed by #1487:** `KilnCMS.Keys.Vault` reads under
    `PREVIOUS_SECRET_KEY_BASE` as well while a rotation is under way, and
    `mix kiln.vault.reencrypt` (`KilnCMS.Release.reencrypt_vault/1` in a
    release) moves every vault column to the new secret. It finds those columns
    by type, never overwrites a value it cannot open, and is safe to run twice.
    `SiteFederation`'s admin-only `:rekey` replaces the actor's keypair under
    the same actor id and sends followers a signed actor `Update`.
    *Residual, and the reason to read the runbook before an incident rather
    than during one:*
    - **Sessions and tokens are still hard cutovers.** `TOKEN_SIGNING_SECRET`
      and `SECRET_KEY_BASE` each sign every user out. The read window covers
      the vault only: `Plug.Session` and `AshAuthentication.Jwt` each derive
      one key from one secret.
    - **The order of steps decides whether data survives.** If the old value is
      retired before the task has run, the vault columns are orphaned exactly as
      before. The only signal is the task's `unreadable` count, a warning in the
      log and the federation panel.
    - **Re-encryption is not revocation.** Backups taken before the task, and
      any other copy of the database, still open with the old secret. After a
      *leak*, the underlying secrets have to be rotated as well: the DKIM key,
      billing and social credentials, and the actor key.
    - **A re-keyed actor depends on its peers.** Servers that ignore actor
      `Update`s keep the old key until they re-fetch the actor, and until then
      the old key still signs traffic they accept.

    Pairs with [`backups.md`](backups.md), where the same `SECRET_KEY_BASE` is
    part of the backup.

    **1.0 verdict (decided, #1535): still accepted at 1.0.** The two gaps this
    item was opened for are closed: the runbook (#1304), and the vault read
    window with `mix kiln.vault.reencrypt` and the actor `:rekey` (#1487). The
    four remaining bullets are properties of the mechanisms, and no change in
    Kiln removes them. Sessions and JWTs are each signed with one secret,
    backups outlive a re-encrypt, and peers cache an actor key. Rotating without
    signing everyone out would need dual-key session verification. That is a
    feature for after 1.0, not a fix.
14. ~~**The collaborative-editing socket is scoped by topic, not by
    tenancy.**~~ **Closed by #655.** The socket token names a user and, since
    #2490, the browser session it was minted for (below), so it establishes
    *who* and nothing more; `CollabChannel.join/3` now
    resolves the topic to a real document, loads it as that user under the
    connection's org, and authorizes the `:autosave` **write** — not the read,
    which is the wider scope and would have let a reader author, since the
    checkpoint persists with `authorize?: false`. The socket resolves its tenant
    from the connect URI, so it is inside `TENANT_STRICT_HOST` like the other
    two; the doc key is rebuilt from the resolved record rather than the client's
    topic string; and `Collab.Crdt.Checkpoint` writes back under the document's
    own org rather than `default_org_id/0`. Every refusal reports the same "not
    found", so the channel answers no question a caller could not already answer
    over HTTP.

    **Authorization runs at connect and join and is not revisited** — *closed
    for the deliberate cases (#675).* An account that was demoted, removed from
    an org, had its scopes or audiences narrowed, or was erased used to keep
    everything its live sockets already held, for as long as the tab stayed
    open, while every HTTP surface refused it immediately.
    `KilnCMS.Accounts.SessionEviction` now drops those sockets from the actions
    that make the change, and all four surfaces can actually be dropped:
    `GraphqlSocket.id/1` returned `nil` (Phoenix for "never disconnectable"),
    `BridgeSocket` is a raw transport with no `id/1` callback and subscribes
    itself, and nothing set a `live_socket_id`, so `/live` was undroppable too.
    Evicting is not re-authorizing: the client reconnects and runs the full
    check again, which is the cheapest correct answer and costs nothing on the
    CRDT hot path. Every action that changes a role evicts after its commit, so
    the reconnect is checked against the new role. So does changing or deleting a
    custom role, for every member who holds it (`Accounts.Changes.EvictRoleMembers`).

    **A temporary role ends by the clock, so an open console page watches the
    clock itself** (`KilnCMSWeb.RoleExpiry`). Nothing is written when a grant
    ends, so there is no action to evict on, and the hourly sweep is only
    housekeeping. Each page of the editor and admin `live_session`s, plugin
    pages included, notes at mount when its reader's grants end, the one on the
    account and the one on the site's membership. From that moment it takes in
    no patch, event, message or async result until it has been judged again:
    it leaves for the access-denied page, or mounts afresh as the remaining
    role. Five pages that hold unsaved text (the content editor, the SEO bulk
    editor, the form builder, the in-context editor and the Presentation
    console) may stay open instead; they read again as the remaining role and
    drop what only the ended one allowed. A test lists those five, so a sixth
    is a decision to review.
    - **Fails closed.** If the database does not answer, the page loads and
      saves nothing until it does. After one minute in the content editor, ten
      elsewhere, it ends and has to mount again. A sign-out from another device
      still acts at once.
    - **Accepted:** what was already on the screen stays there during that wait.
    - *Watch:* an upload's progress callback and a component's `update/2` reach
      no such hook. One that writes must ask `RoleExpiry.ended?/0` first, as the
      content editor's uploads do. The write itself is still authorized against
      the role held at that moment.

    **Periodic re-authorization is the backstop — *closed by #775.*** Eviction
    is prompt but not complete: it fires on the actions wired to it, so an
    authorization change nobody remembered to wire in — a new action that
    narrows a grant, a role-resource edit, a direct `Ash.update` from a
    migration or a mix task — was invisible to a live socket, and so was a
    change to the *document* rather than to the user. `CollabChannel` now
    re-runs `authorize/3` — the same function `join/3` runs, not a second
    spelling of it — against a **reloaded actor**, on a timer and after every
    200 inbound updates, and closes the **connection** when it no longer passes
    (`KilnCMSWeb.SocketReauth.close_connection/1`, the same `"disconnect"`
    broadcast eviction uses), then stops the channel. The order matters and is
    not a detail: a channel that merely stops with `{:shutdown, _}` is a
    `phx_close` frame, which `phoenix.js` treats as a finished leave and never
    rejoins — the room would stay dead in that tab until a reload, buffering
    edits into a channel that would never send them, even after the grant came
    back. A closed socket is what the client recovers from: it reconnects on a
    backoff and rejoins, and every rejoin runs the full `join/3`, refused while
    the grant is narrowed and admitted once it is restored. `BridgeSocket` does
    the same for its read on the same timer (no update count: it accepts no
    writes; and as a raw transport its stop *is* the socket closing). A socket
    opened with an API key also has that **key** re-verified each interval
    (#3521): `reload_actor/1` reloads the owning user but carries the
    connect-time `%ApiKey{}` struct forward unchanged, so the re-check re-reads
    the key fresh by id and runs it through the same `:valid` calculation
    sign-in filters on — revoked, expired, owner erased, or scoped beyond this
    release. Revoking or rotating a key is already wired to eviction and closes
    its sockets at once; the re-read is what closes a key that goes invalid with
    no broadcast behind it — plain expiry, a `revoked_at` written straight to
    the row, or an eviction broadcast lost crossing nodes — within one interval,
    the bridge counterpart of the `/ws/gql` row re-read (#3463). The
    reload is the mechanism: re-running the policies against the actor struct
    the socket connected with would answer from the same stale role, scopes and
    audiences forever.

    **The session is re-checked too — *#2490.*** The token carries the jti of
    the browser session whose editor minted it (`"j"`;
    `ContentEditorLive` mints none when it cannot name its session, and the
    page edits on its own). The connect and every re-check read that session's
    token row (`CollabSocket.session_refused?/3`) and refuse a row that is not
    a live, unexpired `"user"` sign-in of the connecting account, or that
    `IdleTimeout` signs out on this site: idle, revoked, bound to another
    site, or older than the site's last *Sign out everyone*. A connection that
    passes subscribes to `SessionEviction.session_socket_topic/1` after its
    last refusal, so every per-session sign-out closes it at once (a refused
    upgrade leaves the HTTP/1 process alive for keep-alive, which is why the
    subscription waits). The re-check is for what no broadcast reached: a
    message lost between nodes, a revocation by a node on an older release, a
    path that broadcasts nothing, and a session that went idle while no page
    of it was open (expired from the room, `session_idle_expired` with
    `surface: "collab"`). It adds one primary-key read and a cached policy
    lookup to each re-check. A token minted before #2490 has no `"j"` and
    skips both, per account as before; it is accepted for this release only
    and lives a day. Decision:
    [ADR 0087](decisions/0087-a-socket-opened-from-a-sign-in-lives-no-longer-than-that-sign-in.md).

    **The exposure window an operator can rely on is 30 seconds** — the
    interval in `KilnCMSWeb.SocketReauth` — plus the in-flight message. Both
    ends of the bound are load-bearing: the timer covers a room that is
    connected but idle, and the 200-update floor covers one that is busy, since
    at typing speed a timer alone bounds the *time* a revoked editor keeps
    writing but not the *number* of writes. The floor only binds above ~6.7
    updates/second; below that the timer always fires first.

    The interval comes from a measurement, not a round number —
    `MIX_ENV=dev mix run priv/bench/socket_reauth.exs`, on a local Postgres:

    | | | |
    |---|---|---|
    | actor reload | 1 query | 0.31–0.38 ms |
    | document read + `Ash.can?(:autosave)` | 2 queries | 2.7–3.0 ms |
    | **full check** | **3 queries** | **3.0–3.4 ms** |
    | `Crdt.apply_update/2` | — | 0.002 ms |

    Note what that says, because it is the opposite of the assumption the issue
    started from: the check is **not** cheap relative to the CRDT work. It is
    ~1,900x a single update apply, because Yjs runs in a NIF and the check is
    three database round trips. One room's CPU was never the constraint though.
    The binding cost is queries per second across the deployment, and the number
    to reason about is the open-document ceiling
    (`Collab.Crdt.max_documents/0`, 500) at ~5 peers each: 2,500 channels checking every 30s is **+250
    queries/s, or ~0.27 connection-seconds per second — under 3% of the default
    `POOL_SIZE` of 10** — at a ceiling no real deployment sits at. Ten seconds
    would be roughly three times that for a window an operator gains little
    from; sixty would halve it for a window they reason about as "a minute" and
    would have to round up. 30s is the value; it is overridable with
    `config :kiln_cms, :socket_reauth_interval_ms` (and
    `:socket_reauth_update_floor`), both validated so a bad value falls back to
    the default rather than silently disabling the backstop.

    This also makes the mechanism **cluster-safe by construction**, which
    eviction is not: each channel re-checks itself against the database from
    whichever node holds it, so it needs no message to cross a node boundary.

    **Eviction's cross-node reach is reasoned about, not exercised — a
    deliberate decision (#1060), not an oversight.** The deployment genuinely
    is multi-node capable (`DNSCluster` is in the supervision tree, and
    `Phoenix.PubSub` is started with no adapter override, so it defaults to
    the distributed one), and `SessionEviction.evict/2` is one
    `Endpoint.broadcast/3` call — no custom fan-out to get wrong. What this
    codebase does not do, anywhere, is stand up a second BEAM node inside the
    test suite to prove a `Phoenix.PubSub` broadcast crosses one: `Cache.ClusterBust`
    (#739), landed for the identical shape of problem — a local action that
    must reach every node — draws the same line. Its own suite proves the
    writing node's broadcast and a receiving node's handler independently,
    against the same topic, and stops there; it does not spin up a real
    second node either. `SessionEvictionTest` mirrors that scope: every
    trigger, every socket's droppability, and the broadcaster/listener topic
    agreement are all proven on one node, which is what our own code is
    responsible for — `Phoenix.PubSub`'s distributed delivery is upstream,
    third-party behavior this app depends on rather than implements, the same
    way a test suite here does not re-verify Postgres's own transaction
    isolation. `#743` records the identical per-node assumption for the
    pending-sign-in cache, for the same reason. The 30-second backstop
    applies either way, and bounds the cost of trusting this.

    *Residual:* the re-check re-runs the join's rule, so what it catches is
    exactly what a *fresh join* would refuse — no more. A document publish under
    an open room used to make that concrete: `Ash.can?` on `:autosave` does not
    consult the row-level `state == :draft` filter that action carries, so
    publishing does not close the room, and collaborative prose no client
    autosave had captured was lost at checkpoint. That was a data-loss bug
    rather than an authorization one, and it is closed at the publish path
    rather than at the authorization check (#1061):
    `Changes.CheckpointCollabRoom` carries the room's converged prose into the
    publish's own write, and the room is told afterwards so its editors stop
    typing into a document nothing will persist. The authorization re-check is
    unchanged — collaborative editing of published content remains supported.

    **1.0 verdict (decided, #1535): still accepted at 1.0.** Closed by #655,
    #675 and #775. The residual is that the re-check catches exactly what a
    fresh join would refuse, and that is the intended meaning: it is an
    authorization check. Its one data-loss consequence, publishing under an open
    room, was closed at the publish path (#1061). The bound an operator can rely
    on stays 30 seconds (`lib/kiln_cms_web/channels/socket_reauth.ex`), and
    cross-node eviction stays reasoned, not exercised, as #1060 decided.
15. ~~**Webhook deliveries have no anti-replay.**~~ **Closed (0.12.0,
    #1616).** Every delivery carries
    `x-kilncms-webhook-signature: t=<unix>,v1=<hex>`, an HMAC of
    `"<t>.<body>"`, and a `delivery_id` inside the signed body (echoed in
    `x-kilncms-delivery-id`) that stays the same across a delivery's retries.
    A receiver that rejects a `t` outside its window (five minutes is the
    documented default) and remembers the delivery ids it has seen inside that
    window cannot be replayed to. Re-stamping a captured request with a fresh
    `t` does not verify, because `t` is inside the MAC.

    ~~**Remainder.** The original body-only `x-kilncms-signature` is still sent
    during a deprecation period.~~ **Removed in 0.12.0 (#1616).** The
    body-only header, deprecated in 0.10.0, is no longer sent, so there is no
    signature left on a delivery that verifies without a timestamp. A receiver
    that verified only the old header now sees it missing and must move to the
    timestamped one (the 0.12.0 upgrade note). An admin **redelivery** is a new
    delivery with a new id and a fresh timestamp, on purpose. See
    [webhooks.md](webhooks.md#verifying-the-signature).

    **1.0 verdict (decided, #1535 → #1616): fix before 1.0 — done.** The
    timestamped header is the only signature a delivery carries
    (`KilnCMS.Webhooks.timestamped_signature/3`, sent by
    `KilnCMS.Webhooks.DeliveryWorker`), so the covered webhook contract at 1.0
    has no freshness-free signature in it. What remains is the receiver's side
    of the bargain: a receiver that skips the `t` check, or verifies nothing,
    is replayable by construction, and no sender change can fix that.

16. **An org admin's code injection is same-origin with the console when
    `KILN_CONSOLE_HOST` is unset (#1661).** Site code injection (`head_html` /
    `footer_html`, #490) runs on an org's delivery pages. By default the
    editor console answers on that same host, so an injected script can
    `fetch("/editor/…", {credentials: "same-origin"})` in the browser of any
    editor who opens the public site while signed in, and act with their
    session — including a platform admin, who is an admin on every org. On a
    single-org deployment the org admin and the operator are one party and
    this is the operator's own script. On a multi-org deployment it is one
    tenant's admin reaching other tenants' editors, and the operator's.

    The mitigation is `KILN_CONSOLE_HOST` (#740): consoles are then served
    only on hosts no tenant controls, and delivery script is cross-origin to
    all of them. Since #1688 that covers **every** organization: the bare
    console host is the default org's console and `<slug>.<console host>`
    is each other org's, resolved from the host like a tenant subdomain, so
    no org's console shares an origin with any site or with another org's
    console. Cookies stay host-only (`__Host-` in production), so a session
    on one console host is never sent to a site host or to another console
    host. Passkeys keep their RP ID (the `PHX_HOST` host) and are accepted on
    console origins under it, never on tenant site origins
    (`KilnCMS.Accounts.WebAuthn.origin_allowed?/2`). Why one host per org
    and not one shared, org-switching console host:
    [decision record 0011](decisions/0011-each-organization-gets-its-own-console-origin-under-the-console-host.md).

    It stays **opt-in**, because a console host is a DNS and TLS change
    (the host and its wildcard) that Kiln cannot make for an operator on
    upgrade. So Kiln says so: once a second organization exists and
    `KILN_CONSOLE_HOST` is unset, it warns at boot (a `KilnCMS.Config.Report`
    warning, which reaches Sentry), when the second org is created, and on
    `/editor/system` (`KilnCMSWeb.Tenant.console_shares_origin?/0`). See
    [code-injection.md](code-injection.md#read-this-before-granting-the-role).

    **1.0 verdict (decided, #1661; structural gap closed, #1688): closed
    by configuration.** With `KILN_CONSOLE_HOST` set, a multi-org
    deployment isolates every org's console. What remains is the
    unconfigured deployment, which is warned about. Its alternative is to
    treat "org admin" as equivalent to console access and staff it
    accordingly. One edge stays by design: the sign-in and account routes
    are shared (`KilnCMSWeb.Surface`), because members sign in on the site
    for gated content. So a session someone creates *on a site host* is
    same-origin with that org's code injection. It reaches the shared routes
    only, never a console route, and it is a separate session from the
    one on any console host. `/account` is one of them, so on a site's host
    it lists the member's registration on that site only; registrations on
    every site are listed on a console host (`KilnCMSWeb.AccountLive`), on a
    page that host served. With `KILN_CONSOLE_HOST` unset, `/account` lists
    them all nowhere. A platform admin's own page under `/editor/accounts` still
    does, on any site's host, and `/editor/settings` still offers the notices
    for sites the person administers. The member's own data export (`/editor/account/export.json`) is then
    served on every site's host, so on a deployment with more than one
    organization it holds that site's rows only, without the account-wide role,
    audiences and notification settings (`KilnCMSWeb.AccountController`).

    **Backup downloads (part of #2225).** Since #2225 a platform admin can
    download a backup's files, a full dump of every organization, so on an
    unconfigured multi-org deployment that is the most direct thing a
    same-origin script could take with a platform admin's session. The
    download is therefore refused while `KILN_CONSOLE_HOST` is unset and
    there is more than one organization, or while the count can't be told
    ([Backup download](#backup-download-part-of-2225)).
    That closes the **direct** download path only, not the residual: other
    console actions a same-origin script could take with a platform admin's
    session stay open until the console has its own origin. The answer is
    still `KILN_CONSOLE_HOST`. A single-org install with it unset can download,
    following this residual's verdict that the org admin and the operator
    are one party (an open question for the owner in
    [ADR 0089](decisions/0089-a-platform-admin-downloads-a-local-backup-file-through-a-one-minute-link-and-never-while-the-console-shares-an-origin.md)).

    **Where a backup goes, and the instance log.** A download is not the
    only way a dump leaves: a same-origin script could add a destination it
    controls (or point an existing one at itself), trust its host key and
    ask for a backup, which the step chain then sends there. So under the
    same rule, and failing closed the same way, the server also refuses,
    as the person asking: adding, editing, enabling or disabling, testing,
    host-key checking or trusting a backup destination, and adopting a
    backup directory on one (the `DestinationConfig` actions and
    `KilnCMS.Backups`' functions); **Back up now**, **Resume** and
    **Re-send** (the backup lock's request actions); **Rescan** (the
    `Backups.Run` `rescan` action); and reading the
    instance security log, on its page and as CSV. One rule decides all of
    them (`KilnCMSWeb.Tenant.console_origin_refusal/0`), checked when each
    is asked, so an organization added after a page opened counts. The
    `:backups` system actor is never refused, so scheduled backups, the
    step chain, a release console and `bin/backup` keep running: none of
    them is a browser.

    **Every other platform-admin write, and personal data (ADR 0093).**
    The same script could also grant any account the platform `admin` role,
    mint an API key and read it off the page, repoint the instance's mail,
    or change billing, organizations, memberships and invitations. So under
    the same rule a person's platform-admin power authorizes **no write**
    except a closed list of power-reducing ones (canceling a backup, a
    resume or a re-send; revoking an API key; ending or clearing a temporary
    role; signing everyone out; removing a member; revoking an invitation;
    deleting or reordering a backup destination), and **no read of personal
    data** (accounts, memberships, invitations, API keys, passkeys, push
    subscriptions, suppressed addresses, billing webhook events, the instance
    log), except the memberships and invitations of the site the request
    came from, which that site's admin already manages. A removal that would
    hand an account its global role back (its last membership, unless that role
    is a plain viewer's, or a pending one) is refused. The gate
    is structural: it sits in `KilnCMS.Accounts.Checks.PlatformAdmin` and in
    the platform branch of the tier where a check decides on an org a row
    names (`AdminOfMembershipOrg`, the registration queue), so a
    platform-admin action added later is refused until it is put on the
    list on purpose (`KilnCMS.Accounts.ConsoleOrigin`). The console's writes
    that aren't Ash actions (the cache flush, update checks, the mail
    page's DNS check, preflight and test send, the image backend's
    re-check) are refused by the pages themselves. Operational reads stay,
    so the operator can see what is wrong. There is no break-glass: an
    unconfigured multi-org install can't invite, onboard, grant roles or
    mint keys from the console until `KILN_CONSOLE_HOST` is set
    ([ADR 0093](decisions/0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md)).

    Inviting is one such site-admin power (#2451): a script on a site's
    pages driving a visiting admin of **that** site can invite people to it
    at editor or viewer tier, as that admin could. It cannot act for any
    other site: the check requires the invitation's org to be the request's
    tenant, so a script on site A cannot invite to, list, resend or revoke
    site B's invitations through an admin of B (or a platform admin who
    stands admin of B) who visits A. Without that tenant equality, such a
    script could have reached every site the visitor administers.

    What stays open on an unconfigured multi-org deployment is what a
    same-origin script can do with an **ordinary site admin's** session on
    their own sites, and a platform admin's admin power on the site they are
    viewing (`OrgMembership`-free `OrgAdmin` content writes on the request's
    own org): a script there already has that site's admin behind it, and
    the audit log names the operator whose session made the write. The
    answer for both is the same: `KILN_CONSOLE_HOST`.

    **Backup logs (part of #2230).** A backup run's log names destinations,
    hosts, paths and timings across every organization's backups, so the Log
    tab and the log download are refused under the same rule; History itself
    is not, and stays part of this residual
    ([ADR 0092](decisions/0092-a-backup-runs-log-is-shown-and-downloaded-redacted-refused-while-the-console-shares-an-origin-without-an-audit-event.md)).

    **Backup settings (part of #2231).** The Settings tab hides
    `BACKUP_DIR` and the `BACKUP_MEDIA_EXCLUDE` patterns, paths on the
    server, under the same rule, and never shows `BACKUP_RCLONE_REMOTE`'s
    value, `BACKUP_DATABASE_URL` or a refused value's text
    ([The Settings tab](backups.md#the-settings-tab)).

    **Backup history (#3781).** The History tab hides the server's paths
    under the same rule, fail-closed while the console's origin can't be
    told: the backup and media directories, the manifest's path, the last
    run's file paths (their names stay), the off-site target, the rclone
    remote, and the error text of the last run and of imported runs, which
    is `backup.sh`'s and names paths. Kiln's own run errors name variables,
    never paths, and stay. The server's paths are no longer part of this
    residual ([Hidden while the console shares its address](backups.md#paths-hidden-while-the-console-shares-its-address)).

    **Backup setup (part of #2231, #3824).** The setup page adds no stored
    write of its own: its schedule presets, Test and **Back up now** call the
    same actions as the Schedule, Destinations and Backups tabs, refused under
    the same rule at the click and in the action. Its Encryption step can
    generate a backup key, which it shows once and never stores. A script on
    the same origin could read the key off the page, so generating is refused
    under the same rule, at the click
    ([Backup encryption keys](#backup-encryption-keys-part-of-2224)). Its
    hand-off to the Destinations tab (`?new=<kind>&return=setup`) opens only
    a kind that tab offers, through the same refusal, and compares `return` with the
    literal `setup`, never using it as an address, so it is no open
    redirect ([Set up backups](backups.md#set-up-backups)).

17. **Queued mail carries sign-in links, sealed under `SECRET_KEY_BASE`
    (#1843).** Account confirmations, password resets, magic links and
    newsletter confirmations are queued on the `:mail` queue with their
    rendered message, and a newsletter confirmation link never expires.
    Before 1.0 that message sat in the job's args in the clear, and a mailer
    that crashed had the whole email stored as the job's error, shown on
    *Mail* and *Outgoing mail* and sent to the log and Sentry. Now the
    adapter call is guarded, so a crash is recorded by name only
    (`KilnCMS.Mail.MailerCrashError`); no mail server at all holds the mail
    with a reason instead of crashing; the subject and body travel sealed
    with `KilnCMS.Keys.Vault` (`KilnCMS.Mail.open_args/1`) and are dropped
    once the job finishes (`forget_body/1`); `KilnCMS.SentryFilter` strips
    mail bodies from every event; and the delivery panels show an error's
    first line only, with links and addresses removed
    (`KilnCMS.Mail.display_error/1`).

    What remains: anyone holding `SECRET_KEY_BASE` and read access to
    `oban_jobs` can open a pending job's message, which is the same party
    that can already mint sessions. The recipient address stays in the
    clear in the job row, because the delivery panel needs its domain, but
    no longer leaves it (#3668): `KilnCMS.Jobs.Logger` replaces Oban's
    default job logger and never writes a job's `args`, `meta` or `tags`,
    an exception's message has email addresses replaced with `<redacted>`,
    and `KilnCMS.SentryFilter` drops the recipient and subject from a
    failing job's `extra.args` with the body. And the upgrade's scrub
    (`KilnCMS.Mail.Scrub`) reaches only the database: links that an earlier
    release already wrote to logs or Sentry stay there until the operator
    deletes them, and the 1.0 upgrade notes tell them to treat those links
    as exposed. The same goes for recipient addresses and subjects that
    releases before #3668 wrote to the job log and Sentry.

**Not on this list, but named by the 1.0 roadmap: `/api/ask` lets an anonymous
caller drive LLM cost** (see *Other outbound calls* above). **1.0 verdict
(decided, #1535): still accepted at 1.0.** Generation is off by default
(`generator: nil`, `KilnCMS.Ask`). When an operator turns it on, `/api/ask` has
its own `KilnCMS.LLM.Budget` buckets on top of the `:api` limiter. One is per
caller and falls back to the client address; the other is per org and is the
actual spend ceiling. Exhausting either degrades the answer to retrieval-only
instead of failing (`lib/kiln_cms/ask.ex:60-69`). An operator who enables
generation chooses the ceiling. This paragraph is deliberately not a numbered
item, so no reference elsewhere shifts.

**Sockets on a platform proxy see the client through a header Kiln writes
(#2494, [ADR 0115](decisions/0115-the-endpoint-copies-a-trusted-platform-client-address-header-into-an-app-owned-x-header-that-sockets-read-and-clients-can-never-set.md)).**
A WebSocket handshake hands the app only `x-` headers, so on Fly.io and
DigitalOcean App Platform `/live`, `/ws/collab` and `/ws/bridge` used to judge
the platform proxy, not the visitor. Since #2494, `KilnCMSWeb.Endpoint.call/2`,
ahead of socket dispatch, removes every `x-kiln-client-ip` a request arrives
with, then, only while `CLIENT_IP_HEADER` is honoured, copies the platform
header into it. The sockets' budgets, IP block list and admin allowlist read
that copy; the HTTP plug never does. In the same place Kiln strips and writes
`x-kiln-forwarded` (`1` or `0`), on every deployment: whether the request
carried any forwarding header, which a socket can't see for `Forwarded:`. It
only ever withholds access
([ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md)).
What remains is the existing
`CLIENT_IP_HEADER` residual
([deploy-platforms.md](deploy-platforms.md#client-addresses-and-rate-limiting)),
now on sockets as well: an app on the platform's private network that bypasses
the proxy can send the platform header itself. The HTTP admin allowlist gate
already trusted that header, so no surface is wider than it was over HTTP.
Not a numbered item, for the same reason as the paragraph above.

## Operating the dependency audit

`mix deps.audit` ([mix_audit](https://github.com/mirego/mix_audit)) checks
`mix.lock` against mirego's mirror of the Elixir security advisory database,
and `mix hex.audit` checks it against the advisories Hex itself serves. Both
run, because the two databases are not the same: on 2026-09-18 the mirror
knew none of the 89 advisories — six CRITICAL, all in `ash_authentication` —
that Hex listed against the v0.9.0 lock. They run:

- in CI, as its own **Dependency audit** job, on every `mix.lock` in the
  repository. That job also runs `npm audit` on every `package-lock.json`, for
  high and critical advisories;
- every night on `main`
  ([`dependency-audit-nightly.yml`](../.github/workflows/dependency-audit-nightly.yml)),
  which keeps an issue open while the audit fails;
- on every release tag, for the root `mix.lock` and the production
  dependencies in `assets/`. A failure there stops the image from being
  published, unless a maintainer runs the workflow by hand with a reason
  ([releasing.md](releasing.md#cutting-a-release)); and
- locally as part of `mix precommit` (the two Mix audits).

A new advisory affecting a locked dependency fails the CI job — including on a
PR that changed no dependencies, since the advisory database moves independently
of this repo. It is a separate job, and not a required one, so that failure
neither buries the lint and test results of an unrelated change nor blocks it.
Remediate by upgrading the dependency; if no fixed version exists, document the
accepted risk and acknowledge the advisory (mix_audit's ignore options; the `:hex` section of `mix.exs` for `hex.audit`)
rather than dropping the check.

The CI job fetches the advisory database explicitly before auditing. mix_audit
clones it at run time and discards the exit status of its own git commands, so a
failed fetch would otherwise leave it with zero advisories and report a green
"No vulnerabilities found" — a pass that verified nothing.
