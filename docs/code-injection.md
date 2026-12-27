# Code injection (#490)

Per-site custom `<head>` / footer HTML for the **delivery site** — the Ghost
"code injection" analogue. This is where an org puts its own analytics snippet,
a search-console verification tag, or a support widget.

It is also the answer to the recurring analytics question: Kiln ships **no**
tracker and does not need to. An org admin adds Plausible, Matomo or GA
themselves, as their decision.

Configure it at `/editor/code-injection` (org admin only).

## The trust model, stated plainly

Everything you paste is emitted **verbatim**. There is no sanitizer, because a
sanitizer would defeat the feature — the point is to run a `<script>`. So this
is stored XSS by design, and what bounds it is *who* can write it and *where* it
lands:

- **Org admins only** may write, resolved against the request's org. It lives on
  its own resource (`KilnCMS.CMS.SiteCodeInjection`) rather than alongside
  branding, so the much larger blast radius is not attached to an ordinary
  settings surface.
- **Delivery only** may render it. `KilnCMSWeb.Plugs.CodeInjection` runs in the
  `:delivery` pipeline and nowhere else. The root layout is shared with the
  editor console, so this is enforced by *which pipeline the plug lives in*
  rather than by a condition in a template, and no reviewer has to keep
  remembering it.
- **Every change is versioned and attributed.** "When did this site start
  loading that script, and who added it" is answerable from the version trail.

## Read this before granting the role

**The console shares an origin with the site.** `https://acme.example/editor`
and `https://acme.example/` are the same origin. Script on the public site is
therefore same-origin with the console: it never has to render *inside* a
console page to reach one. A snippet can call
`fetch("/editor/…", {credentials: "same-origin"})` in the browser of anyone
who loads a public page while signed in, and the **Connections** field on this
same form is where the exfiltration endpoint gets allowed.

The account that matters here is a **platform admin**, who is an admin on every
org. So on a shared-origin deployment, granting one site's admin code injection
is close to granting them the console.

This is inherent to same-origin code injection — Ghost's works the same way —
and the mitigation is deployment-level, and now built in (#740):

- **Serve the console from hosts no tenant controls.** Set
  `KILN_CONSOLE_HOST=console.example.com`, with DNS and TLS for it and for
  `*.console.example.com`. Every console route is then served **only** on
  console hosts: the default org's at `console.example.com`, and every other
  org's at `<slug>.console.example.com` (#1688). An editor who types `/editor`
  on their site is redirected to their org's console host. Console hosts serve
  **no tenant content**, so a snippet on `acme.example.com` is cross-origin to
  every console: the consoles' cookies are not attached to its requests and
  their DOM is not reachable. No two orgs' consoles share an origin either.
  Which routes are "console" is a decision the router owns
  (`KilnCMSWeb.Surface`), pinned by a test, not a prefix guess: `/api`,
  `/auth` and `/media` all begin routes on both sides. Keep the console host
  under `PHX_HOST` so passkeys work there. Do this before you hand this role
  to anyone you would not also make a platform admin.
- Or treat "org admin" as equivalent to console access on that deployment, and
  staff it accordingly.

On a **multi-org** deployment this is one tenant's admin reaching every other
tenant's editors, so Kiln says so: once a second organization exists and
`KILN_CONSOLE_HOST` is unset, it warns at boot, when the second org is created,
and on `/editor/system` (#1661). The console host stays opt-in rather than
forced, because it is a DNS and TLS change Kiln cannot make for you on upgrade.
Set `KILN_CONSOLE_HOST` on multi-org installs; since #1688 it isolates every
org's console, not only the default org's. Until it is set, a multi-org
install withholds a platform admin's power from the console, as described in
the next section. It also does that while a server can't tell how many
organizations there are. See
[threat-model.md](threat-model.md#residual-risks), residual risk 16.

### What a platform admin cannot do while the console shares an origin

With `KILN_CONSOLE_HOST` unset and more than one organization, a platform
admin's role stops authorizing anything a snippet could use to take over the
instance ([ADR 0093](decisions/0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md)):

- **No platform writes.** Granting roles, minting API keys, inviting or adding
  members, editing memberships and custom roles, creating or changing
  organizations, mail and billing settings, platform alerts, making or
  rotating the provenance keys, backup schedules and destinations, Back up now,
  Resume, Re-send, Rescan, backup downloads, the cache flush, update checks and test
  sends are all refused. A new platform-admin action is refused too, until it is added to
  the list below on purpose.
- **Only power-reducing writes.** Canceling a backup, a resume or a re-send;
  revoking an API key; ending a temporary role; signing everyone out;
  removing a member; revoking an invitation; and deleting or reordering a
  backup destination still work. None of them gives anyone anything, and they
  are what you reach for while something is wrong.
- **No personal data.** Other accounts, API keys, passkeys, push
  subscriptions, suppressed addresses, billing webhook events and the
  instance security log read as empty. Your own account still reads, and you
  can still edit your own profile and passkeys. The one exception is the site
  you are on: its memberships and invitations still list on its Team page
  (without the accounts behind them), because that site's admin already
  manages those people. So removing a member, revoking an invitation and
  ending a temporary tier work there. Revoking another account's API key or
  ending its platform role can't be done from the console until
  `KILN_CONSOLE_HOST` is set.
- **Operational pages stay readable.** Backup history and schedules, mail and
  billing settings, the System page and plugin health still show, with a
  notice naming `KILN_CONSOLE_HOST` and the write controls turned off.

This is a change in what an operator can do on such an install: there is no
way to invite anyone, onboard a site, grant a role or mint a key from the
console until `KILN_CONSOLE_HOST` is set. Scheduled backups and `bin/backup`
keep running. A platform admin's own site admin power on the site they are
viewing is not withdrawn: a snippet on that site already has that site's admin
behind it.

The `:delivery` pipeline keeps the markup out of console *pages*. It does not
make a same-origin script harmless — only a separate origin does.

## CSP: why your snippet needs an allowlist

Delivery serves a strict policy — `script-src 'self' 'nonce-…'`. Under it a
pasted vendor snippet does nothing at all: an external `<script src>` is blocked
on origin, an inline one on the missing nonce. Silently breaking every snippet
would make this a support trap, so the settings form carries what the snippet
needs to run:

| Field | Adds to | Use for |
|-------|---------|---------|
| Scripts | `script-src` | the host your `<script src>` loads from |
| Connections | `connect-src` | where the script `fetch`es / beacons to, and any websocket it opens (`wss://…`) |
| Images | `img-src` | tracking pixels, remote badges |

One origin per line, e.g. `https://plausible.io`. A leading `*.` and a port are
allowed. Connections alone also takes a `wss://` origin: the stock policy's
`connect-src` is `'self'` only, and an `https://` source does not cover a
websocket to the same host, so a chat widget that talks to
`wss://relay.widget.example` needs that exact origin listed. Keyword sources (`'unsafe-inline'`, `'unsafe-eval'`, a bare `*`,
`data:`) are **refused** — each of them would switch off the policy the list
exists to extend. Plain `http://` is refused except for `localhost` /
`127.0.0.1`, so a local Matomo works in development without a published site
shipping a plaintext tracker.

**Inline `<script>` blocks need nothing from you.** On save, Kiln hashes each
inline script body and adds it to the policy as `'sha256-…'`. The saved hashes
are listed on the settings page, so you can confirm the browser will permit the
script you just pasted without opening a console.

### Why hashes and not nonces

A nonce is per-request, so it cannot survive into anything cached or exported. A
hash is a property of the snippet, so the same policy is correct whether the page
was rendered live or came from a cache. Editing the snippet re-derives the
hashes on the same write, so the two can never drift apart — a snippet whose
hash was stale would be blocked, and blocked-with-no-explanation is the worst
failure this feature can have.

The extraction is deliberately literal about what a browser hashes: the bytes
between `<script …>` and the first `</script`, with no entity decoding. One
known limit — a `>` inside a quoted attribute of the start tag ends the tag
early, so that script's hash will not match and the browser will block it. Put
such an attribute on a wrapper element, not on the `<script>`.

## Example: Plausible

Head HTML:

```html
<script defer data-domain="example.com" src="https://plausible.io/js/script.js"></script>
```

Scripts: `https://plausible.io`
Connections: `https://plausible.io`

## What this does not cover

- **The editor console.** By design — see above.
- **Headless consumers.** They own their own `<head>`; nothing here reaches
  `/api/*` or GraphQL.
- **Static export.** `mix kiln.export.static` writes *fired artifacts* — body
  fragments and JSON, never a full HTML document — so there is no `<head>` for
  it to inject into. Whatever renders those fragments into a page owns its own
  `<head>`, and its own CSP. The same is true of a CDN in front of the delivery
  site: the policy is a response header, so it comes from whatever serves the
  response.
- **Per-content injection.** Deliberately out of scope; that is what blocks are
  for.
- **Kiln's own scripts.** Most delivered pages load the small `public.js`,
  not `app.js` (#2402), so a snippet there finds no `window.liveSocket` or
  any other `app.js` global. A snippet should depend only on what it loads
  itself. See [Which script a page loads](frontend-assets.md#which-script-a-page-loads).

## Turning it off

The settings page has a **Serve these snippets** switch, separate from clearing
the fields, so an operator debugging a broken third-party script can disable it
and re-enable it without losing the snippet — and without that round trip being
invisible in the version trail. **Remove** deletes the row entirely.

Either takes effect **immediately, on every node** (#739). The resolved snippet
is cached per org, and the cached struct carries the CSP sources that let the
script run as well as the HTML — so a node-local invalidation would have left
every *other* node serving the revoked script, under its widened policy, until
the five-minute TTL expired. The switch and Remove both broadcast the
invalidation across the cluster.

The broadcast is best-effort, not a distributed cache: a node that is
partitioned or still booting misses it, and the TTL is what backstops those. On
a healthy cluster the window is milliseconds rather than minutes.
