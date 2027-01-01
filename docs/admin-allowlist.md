# Restricting sign-in to your networks

A site admin can limit the console and every sign-in page to a list of IP
addresses and ranges, such as an office network or a VPN (#2248). From any
other network, those pages answer "Not available from this network", so a
stolen password is of no use to someone outside.

The list belongs to one site (organization). It is **off** until you add an
entry, and an empty list means off. A list on one site does not apply to
another site on the same installation.

By default the list gates sign-in too, for everyone. A site whose members or
apps sign in from anywhere can turn **Also restrict sign-in** off (#2493): the
console stays behind the list, and sign-in opens to every network. See
"Let members sign in from anywhere".

## What it covers, and what it does not

While the list is on, everything in the first column is refused from an
address that is not on it. The second column is never affected. The rows
marked † follow **Also restrict sign-in**: with it off, they are not affected
either.

| Refused from outside the list | Not affected |
|---|---|
| The console: every `/editor/**` page, `/media` (the media library), editor previews under `/editor/preview/...`, and plugin console pages | The public site, `/membership`, forms, feeds and search |
| The console's downloads: the content, fields, translations, forms entries, analytics, governance and security-log exports, and `/editor/account/export.json` | `/account` (a reader's own settings page), `/account/two-factor` (the two-step sign-in setup page) and `/sign-out` |
| `/setup` (the first-run wizard) | Media downloads, transforms and streams (`/media/:id/...`), `/uploads/*` and static assets |
| † Every sign-in route, for **everyone**, members included: `/sign-in`, `/register`, password reset, magic links, passkeys, single sign-on (`/auth/*`), the two-factor prompt `/sign-in/verify` (and its passkey routes under `/sign-in/verify/passkey`), sign-in unlock links (`/sign-in/unlock`, `/auth/unlock/...`), account confirmation and invitations (`/auth/invite/...`) | `/preview/...` links (token preview) |
| † Headless sign-in: `POST /api/auth/sign_in` and `/api/auth/sign_in/verify`, and headless recovery requests, `POST /api/auth/recovery` | JSON:API, `/gql` and REST with an API key or a token already issued; MCP with an API key; `/ws/bridge` with an API key or a preview token; `/ws/gql` with a token already issued (it takes no API key). The monitoring endpoints are the exception (left) |
| The monitoring endpoints, `GET /api/security/posture` (#2521), `GET /api/security/plugin-health` (#2571) and `POST /api/security/plugin-health/check` (#3136), with any credential, API keys included | |
| Opening a console page's live connection (LiveView), and pages already open when the list changes; † the same for a sign-in page | `/up` and `/ready` health checks |
| The collaborative-editing socket, `/ws/collab` | |

Consequences to plan for before you turn it on:

- **Members and readers sign in through the same pages.** If your site has
  members who sign in for gated content, they can only sign in from listed
  networks while the list is on and **Also restrict sign-in** is on (the
  default). People already signed in keep reading.
- **Apps that sign people in are restricted too**, under the same setting. A single-page app, a native
  or mobile app, or a website's own sign-in form that calls
  `POST /api/auth/sign_in` from the user's device only works from listed
  networks. A front end that signs in from its own server needs that server's
  address on the list. Tokens already issued and API keys keep working
  anywhere, except on the monitoring endpoints below.
- **Monitors need a listed network.** `GET /api/security/posture`
  ([monitoring](api.md#security-posture-monitoring)) is a map of what is off
  on the site, and `GET /api/security/plugin-health`
  ([monitoring](api.md#plugin-health-monitoring)) lists the installed plugins
  and what is wrong with them, so both are gated like the console, even for an
  API key. So is `POST /api/security/plugin-health/check`
  ([start a check](api.md#start-a-plugin-health-check)), which makes the
  server ask hex.pm. Add the monitor's outgoing address to the list.
- **Plugin health is the installation's, the list is the site's.** The
  plugin health report is the same on every site's host, but the only network
  gate in front of it is the allowlist of the site whose host the request
  uses, as for the posture's installation checks and **System → Plugins**. A
  platform administrator's key called on the host of a site with no list
  answers from any network. If you rely on the list to keep that report in,
  call it only on a site that has one, and turn one on for every site whose
  host a platform administrator could use.

The gate runs after the site's [block list](ip-blocking.md): an address that is
both blocked and allowlisted is blocked.

## Turn on the allowlist

You need the admin role on the site. Editors and viewers do not see the page.
Before you start, find out which addresses your network uses: your office's
public IPv4 address or range, your VPN's exit addresses, and the IPv6 range
too if your network has IPv6.

1. Open **Admin allowlist** under **Configure → Sign-in & access** in the
   console sidebar, or go to `/editor/admin-allowlist`. The page reads "Off:
   people can sign in from any network." and shows the address Kiln sees you
   at, for example "Your address: 203.0.113.7 (included)", with a note on
   whether you are connected over IPv4 or IPv6.
2. If the page shows **Kiln can't see your real address.**, stop here and fix
   your proxy settings first (see "Behind a proxy" below). **Save** is
   disabled until then.
3. In **Allowed addresses and ranges**, type one entry per line: an IPv4 or
   IPv6 address (`203.0.113.7`, `2001:db8::5`) or a range
   (`198.51.100.0/24`, `2001:db8:1:2::/64`). Commas and spaces also separate
   entries.
4. Select **Add my address** to put your own address in the list: the address
   itself for IPv4, its `/64` for IPv6 (your device's IPv6 address changes
   within that range as it rotates). If Kiln sees you at two addresses, one
   IPv4 and one IPv6, both are added.
5. Select **Save**. Turning the list on does not apply it yet. You see
   "Saved, but not applied yet: the new list leaves out networks the current
   one allows. Confirm it within 10 minutes from a network on the new list, or
   it lapses and the current list stays.", and a banner, **A new list is
   waiting for confirmation**, shows the entries and the time it lapses.
6. Select **Confirm new list** in the banner. You see "The new admin allowlist
   is confirmed and now applies." and the status line reads, for example, "On:
   3 networks can open the console and sign in."

From then on, a request from any other address gets the refusal page, on every
node, at once (see "How fast a change takes effect").

## Confirming a change that narrows the list

The lock-out check (below) proves the list admits the address you are at now.
It can't foresee a NAT or egress pool, a VPN or a corporate proxy that sends
your next request from a different address. So a save that could shut out
someone the current list lets in waits for a second request, from inside the
new list, before it applies. Your router's firewall does the same. A save
waits when it:

- turns the list on;
- turns **Also restrict sign-in** on while the list is on;
- leaves out any address the current list covers. The new entries count
  together: replacing `203.0.112.0/23` with its two halves,
  `203.0.112.0/24` and `203.0.113.0/24`, covers the same addresses and applies
  at once.

A save that adds networks, turns **Also restrict sign-in** off, or turns the
list off applies at once. A save that adds one network and removes another
waits as a whole.

While a list waits:

- **The current list keeps applying.** The gates never read the new one, so
  nobody is refused by it yet.
- **Confirm new list** sends an ordinary request, which must come from an
  address the new list admits, and also passes the current list's check. Any
  admin of the site may confirm; the security log records who. If the new list
  leaves out an address of yours (the page's or its live connection's), the
  button is disabled and the banner says "The new list doesn't include your
  address `<ip>`, so you can't confirm it from here." Kiln checks both
  addresses again when you confirm. The live connection's comes from the page
  itself, signed for you, this site and this list, so the button works only
  from an open allowlist page.
- **Discard** drops the new list. The current one stays.
- **Saving again** ends the waiting list, and the message after **Save** says
  so. A list that must wait too replaces it and restarts the 10 minutes: "It
  replaces the list that was waiting for confirmation." One that applies at
  once drops it: "The new list that was waiting for confirmation was dropped,
  not applied."
- **After 10 minutes** it lapses: the banner goes and the current list stays.
  The security log records the lapse within about 5 minutes. Save the list
  again to retry.
- Another admin's open allowlist page shows the banner without a reload.
  Confirming checks that the list is still the one your page showed: if
  someone saved another in between, you see "The pending list changed after
  you loaded the page. Review the new one, then confirm it."
- It also checks that the **current** list is still the one the new list was
  compared with when you saved. If it is not, you see "The current list changed
  after the new one was saved, or Kiln was being upgraded at the time. Save the
  new list again, then confirm it."

The 10 minutes are fixed, not a setting. Nothing has to run when they end: the
new list was never applied, so there is nothing to undo. A background job
(`KILN_ADMIN_ALLOWLIST_LAPSE_CRON`, every 5 minutes) only records the lapse and
clears the entries that were waiting.

A complete list for an office with a fixed IPv4 range, a dual-stack IPv6
prefix and a VPN exit address:

```text
198.51.100.0/24
2001:db8:1200::/48
203.0.113.7
```

Each entry is stored in one spelling: a bare address gets its `/32` or `/128`,
host bits are cleared (`198.51.100.9/24` becomes `198.51.100.0/24`), IPv6 is
compressed and lowercased, an IPv4-mapped IPv6 range is stored as the IPv4
range it means, and duplicates are dropped. So the list above is saved as
`198.51.100.0/24`, `2001:db8:1200::/48` and `203.0.113.7/32`.

To turn the list off, select **Turn off** and confirm "Turn the admin allowlist
off? Anyone will be able to sign in from any network." You see "Admin
allowlist turned off." Emptying the text box and saving does the same. Turning
off applies at once, and drops a list waiting for confirmation.

## Let members sign in from anywhere

**Also restrict sign-in** is a checkbox in the same form, on by default, so a
list saved before the setting existed keeps gating sign-in after an upgrade.

To let members, readers and apps sign in from any network while the console
stays behind the list:

1. Open `/editor/admin-allowlist`.
2. Clear **Also restrict sign-in**.
3. Select **Save**. The status line reads, for example, "On: 3 networks can
   open the console. Anyone can sign in from any network."

With it off:

- Every sign-in route (the † rows above) and the headless
  `POST /api/auth/sign_in`, `/api/auth/sign_in/verify` and
  `/api/auth/recovery` answer from any network. The two always follow the
  same setting.
- The console, `/setup`, `/ws/collab`, `GET /api/security/posture`,
  `GET /api/security/plugin-health` and
  `POST /api/security/plugin-health/check` are still refused from outside the list. An admin who signs in from elsewhere is
  signed in, and the console still answers "Not available from this network".
- Console pages that are open keep their live connection only while their
  address is listed, as before. Sign-in pages that are open are not sent away
  until **Also restrict sign-in** is back on and their address is not listed.

Clearing the box applies at once. Ticking it again narrows who can sign in, so
that save waits for **Confirm new list**
(see "Confirming a change that narrows the list").

**What this gives up.** With sign-in restricted, a stolen password is useless
from outside the list. With it off, a password (and its second factor, if the
account has one) works from anywhere. For an admin, that is a token from
`POST /api/auth/sign_in` with the admin's full role, which JSON:API, GraphQL
and MCP accept from any network: those APIs are not gated by the list.
Before turning it off,
[require two-step sign-in](two-factor-auth.md#require-two-step-sign-in-on-your-site)
of administrators at **Organization → Two-step sign-in** (`/editor/two-factor`).
Past the grace period, an admin with no second factor then gets no token
from `POST /api/auth/sign_in` (`403` `second_factor_required`), and a token
they already hold stops working.

The Security posture page (and `GET /api/security/posture`) still passes the
admin allowlist check, and says "Sign-in is open to every network"; its facts
carry `sign_in_restricted: false`. If the list cannot be read (see "When the
list cannot be read"), sign-in answers `503` too, even with the setting off:
the last-known "off" that keeps a site without a list working through a
database blip applies only to a list that is off entirely.

Only a site admin can change the setting, the same as the list. It has no
effect while the list is empty. **Turn off** keeps it as it was, so turning
the list back on later starts from your last choice.

### Entries the form refuses

The messages are shown in the console language (English, Spanish, French).

| Message | Meaning |
|---|---|
| `<entry>` is not an IP address or range. | Not an address. Leading zeros in an octet (`010.0.0.1`) are refused. |
| `<entry>` is too broad: use at least /8 for IPv4 or /16 for IPv6. | A range that wide admits a large part of the internet. `0.0.0.0/0` and `::/0` land here. |
| `<entry>` includes loopback (127.0.0.0/8 or ::1), which can't be listed. | Behind a proxy on the same machine that is not declared, every request arrives from `127.0.0.1`, so listing loopback would admit everyone. |
| The list can hold at most 100 entries. | A list holds at most **100** entries; use ranges if you need more. |

### The lock-out check

Kiln refuses to save a list that would shut you out. There is no "save
anyway". The check runs on every save, before a narrowing save is held for
confirmation (see "Confirming a change that narrows the list").

| Message | Meaning |
|---|---|
| This list doesn't include your current address, `<ip>`. Add it, or a range that contains it, so you aren't locked out. | Your address is not in any entry. **Add my address** fixes it. |
| This list must include both of your current addresses, `<ip>` and `<ip>`. Add them, or ranges that contain them, so you aren't locked out. | Your page loaded over one address and its live connection arrived over another (a dual-stack network using IPv4 for one and IPv6 for the other). Both are checked on every visit, so both must be listed. |
| Kiln is seeing a proxy's address, not yours: a forwarding header arrived that nothing is configured to trust. ... | See "Behind a proxy". |
| The proxy in front of Kiln didn't say where this page's live connection comes from, so any list would lock you out of the console. ... | The page loaded normally, but its live connection came through a proxy whose header names no visitor. List only the proxies' own addresses in `TRUSTED_PROXIES`, and check `TRUSTED_PROXY_HEADER`. A pending list can't be confirmed from here either. |
| Your address could not be determined, so this list can't be checked against it. Reload the page and try again. | The page has no record of the address it was loaded from. Reloading fixes it. |

Turning the list off is always accepted.

The page also warns, without refusing, when your address is in private,
carrier-grade NAT (`100.64.0.0/10`), unique-local (`fc00::/7`) or link-local
space: "This looks like a private or shared address, which may be your proxy's
or your provider's: adding it admits everyone behind it." Kiln is then most
likely seeing a proxy or a NAT, not you.

## Save the list from a script

A script, a seed or a remote shell (`bin/kiln_cms remote`) saves the list
through the same actions as the page, so the same two rules apply: the
lock-out check, and the confirmation of a save that narrows the list. Nobody
clicks **Confirm new list** for a script, so it confirms its own save:

```elixir
alias KilnCMS.{Accounts, CMS}

admin = Accounts.get_user_by_email!("you@example.com", authorize?: false)

opts = [
  actor: admin,
  tenant: Accounts.default_org_id(),
  # Where the site's admins connect from: their requests, and their pages' live
  # connections. The same address twice, unless they have IPv4 and IPv6.
  context: %{client_ip: {203, 0, 113, 7}, socket_ip: {203, 0, 113, 7}}
]

{:ok, row} =
  CMS.save_site_admin_allowlist(
    %{cidrs: ["203.0.113.0/24", "2001:db8:1200::/48"], restrict_sign_in: true},
    opts
  )

# `pending_at` is set when the save is waiting, and nil when it applied at once.
{:ok, row} =
  if row.pending_at,
    do: CMS.confirm_site_admin_allowlist(row, %{pending_at: row.pending_at}, opts),
    else: {:ok, row}

row.cidrs
#=> ["203.0.113.0/24", "2001:db8:1200::/48"]
```

- The actor is an admin of the site, and the security log names them for both
  the save and the confirmation.
- `client_ip` is an address as an Erlang tuple, and the new list must admit
  it. Without it both calls are refused, because there is nothing to check
  the list against. Kiln takes the script's word for it: give the address an
  admin really uses, or the check protects nobody.
- `socket_ip` is the address of an admin's live connection, checked the same
  way. The confirmation is refused without it. If your admins have both IPv4
  and IPv6, give one of each.
- Send `restrict_sign_in` on every save. Left out, it goes back to `true`.
- `pending_at` must be the one the save returned. If someone saved another
  list in between, the confirmation is refused.
- A script that only saves leaves a narrowing list waiting. The save still
  returns `{:ok, row}`, with the old list in `row.cidrs` and the new one in
  `row.pending_cidrs`, and it lapses after 10 minutes unless an admin
  confirms it on the page.
- `CMS.discard_site_admin_allowlist_pending(row, opts)` drops a waiting list.
- Saving `cidrs: []` turns the list off at once and needs no `client_ip`.

An operator who only needs to let admins back in uses
[`KilnCMS.Release.admin_allowlist`](#recovering-from-a-lock-out) instead. It
needs no admin and no address, and never waits.

## Behind a proxy

The allowlist judges the address `KilnCMSWeb.Plugs.ClientIp` resolves, the same
one the rate limits and the block list use. Behind a reverse proxy that is the
proxy's address unless the proxy is declared:

- Behind your own proxy (Coolify, Traefik, nginx, a load balancer), list every
  hop in `TRUSTED_PROXIES`, private addresses included, and set
  `TRUSTED_PROXY_HEADER` if the proxy writes a header other than
  `X-Forwarded-For`
  ([Behind your own proxy](deploy-platforms.md#behind-your-own-proxy)).
- On Fly.io, Railway or DigitalOcean App Platform, set `CLIENT_IP_HEADER` (the
  provided `fly.toml` and `.do/app.yaml` already do).
- With nothing in front of Kiln (no proxy, load balancer or CDN), set
  `TRUSTED_PROXIES=none`. The connecting address is then the visitor's, whatever
  headers a request carries, and neither refusal below for a forwarding header
  applies. Don't set it behind a CDN or load balancer: the page would take that
  address for yours, and a list holding it would let everyone in.

See [Environment variables](environment-variables.md) for all three. When a
forwarding header arrives and neither is set, or it comes from an address
`TRUSTED_PROXIES` doesn't list, the allowlist page shows **Kiln
can't see your real address.** and refuses to save a list. The same happens
when a proxy on your side (a corporate proxy) adds `X-Forwarded-For` to your
requests. If visitors otherwise connect to Kiln directly, `TRUSTED_PROXIES=none`
ends that.

**When Kiln can't tell who the visitor is, a list refuses them.** That happens
when a listed proxy sends no address, or one that can't be read, when the
visitor's own address is inside a range `TRUSTED_PROXIES` lists, when a
forwarding header comes from an address `TRUSTED_PROXIES` doesn't list, on a
platform with `CLIENT_IP_HEADER` when that header is missing, and on any other
host where `CLIENT_IP_HEADER` is set (Kiln ignores it there) without
`TRUSTED_PROXIES` when a forwarding header arrives. The visitor is
refused even if the proxy's own address is on the list, because everyone behind
the proxy has it
([ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md)).
The refusal page then shows the proxy's address. If this shuts out every admin,
see [Recovering from a lock-out](#recovering-from-a-lock-out) and fix the proxy
settings before you turn the list back on.

### On Fly.io and DigitalOcean App Platform

With `CLIENT_IP_HEADER` set (the provided `fly.toml` and `.do/app.yaml` set
it), Kiln copies the platform's client-address header (`Fly-Client-IP`,
`do-connecting-ip`) into a header of its own that live connections can read.
So a page's live connection and the collaborative-editing socket are judged on
your own address, as everywhere else. Kiln removes that header from any
request that arrives with it, so a visitor can't choose it. See
[ADR 0115](decisions/0115-the-endpoint-copies-a-trusted-platform-client-address-header-into-an-app-owned-x-header-that-sockets-read-and-clients-can-never-set.md).

A page and its live connection must both come from a listed address. If your
network gives you both IPv4 and IPv6, the page and the live connection may use
different ones. List both.

When a live connection can't see your address (with
`TRUSTED_PROXY_HEADER=forwarded`, because live connections never receive that
header, or on a request that reached Kiln without a proxy's or the platform's
header), Kiln relies on the address the page's own
HTTP request was admitted from. It accepts that address for **5 minutes**
after the page loaded. After that, a reconnect or a move to another console
page reloads the page in full, once, and the reload is checked again. A page
with unsaved text doesn't reload by itself: a notice asks you to copy the text
and then reload. If you are
still on a listed network you see an occasional full page load and nothing
else. The collaborative-editing socket follows the same rule, for the page that
opened it. It connects when the document's first rich-text block opens, so
adding that block more than 5 minutes after opening the page reloads the page.

## What a refused visitor sees

- **A page in a browser:** a `403` page titled "Not available from this
  network": "This site only allows sign-in and its admin console from networks
  its administrators have approved. Connect through your organisation's network
  or VPN, or ask a site administrator." It shows "Your address appears as
  `<ip>`." (their own address only, so an admin on the wrong network or behind
  a misconfigured proxy can tell what is going on) and a **Go to the site**
  link.
- **A page that was already open:** it is sent to `/editor` by a full page
  load, which gets the page above.
- **A page whose live connection is refused:** the page came from a listed
  address and its live connection from one that isn't. The tab goes to a page
  titled "The console can't connect from this network" and stays there. It names
  no address. The usual cause is a network with both IPv4 and IPv6 of which only
  one is listed: list both. If Kiln couldn't read the list, or couldn't tell
  where the connection came from, the page is titled "Kiln can't check this
  connection right now" instead. **Try again** opens the console.

  If the page holds something unsaved, it stays open. Outside the content editor
  Kiln can't always tell whether what you typed into a form was saved, so the page
  may stay open after a save as well. A notice names the cause, the text stays on
  the page, and the page connects again by itself, at first
  after a second or so and later about every 20 seconds. Once a connection is
  accepted (you are back on a listed network, or an admin has added yours) the
  text is saved as usual. A form that you had to click to open may not come back
  with the page, and what you typed is not put over a value somebody else has
  changed meanwhile: a message then says that some changes could not be restored.
  **Leave this page** gives up on it, and the browser
  asks first. Unsaved text is not stored anywhere else, so closing the tab
  loses it. If the page can't be let in by waiting (it has to be loaded again, or
  you have been signed out), the notice says so: copy the text, then reload.
- **A content editor open for collaborative editing:** when its
  collaboration connection is refused, the page reloads, and the reload is
  checked like any other page load. Text the others did not get yet is put in
  the page's own form first, and the page waits up to 10 seconds for unsaved
  changes to be saved. If something is still unsaved then, the browser asks
  before it leaves. It doesn't ask when the only thing waiting is text another
  editor is saving for you. If someone else saved the document in the meantime,
  the page shows the usual conflict banner and stays until you have dealt with
  it.
  Someone who stays on the page goes on editing on their own. If others are
  still editing the document together, their version may be saved over that
  text; it is then in the document's version history.

  If the page loads again but its collaboration connection is refused again,
  the tab goes to a page titled "Editing together isn't available from this
  network" and does not reload again. The usual cause is a network with both
  IPv4 and IPv6 of which only one is listed: list both.
- **The headless sign-in and the monitoring endpoints:** `403` in the
  API's error format, with `cache-control: no-store`:

  ```json
  {"errors": [{"status": "403", "code": "network_not_allowed", "detail": "Not available from this network"}]}
  ```

  Branch on `code`, not on `detail`: the detail is the browser page's
  heading, and may be translated.

## How fast a change takes effect

- **Saving in the console** clears every node's copy of the list at once, and
  open console and sign-in pages whose address the new list does not admit
  leave at once. A save that narrows the list does this when it is confirmed,
  not when it is saved. An open collaborative-editing session closes at its next
  periodic re-check.
- **A change made directly in the database** is seen within **one minute**,
  when each node's copy expires. Open pages are not told; they are checked
  again when they next connect.

## When the list cannot be read

The allowlist **fails closed**. If a node cannot read a site's list (the
database is down or overloaded), the console and sign-in pages answer `503`
"Temporarily unavailable" ("Sign-in is temporarily unavailable. Try again in a
minute.", with `retry-after: 30`), the headless sign-in and the
monitoring endpoints answer `503` `temporarily_unavailable` (detail "Temporarily
unavailable", also with `retry-after: 30`), and live connections are refused. A list that
disappears under load would turn the control off exactly when it is needed;
the console and sign-in cannot work without the database anyway. The public
site does not read the list and keeps serving.

The one exception: if the last time this node read the site's list it was
**off**, it keeps treating it as off through a failed read, so a database blip
does not take down the console of every site that never turned the allowlist
on. That memory lasts a day, is per node, and any save replaces it on every
node.

The application log says `admin allowlist lookup failed, serving the fallback
for this request: ...`, at most once a minute per node.

## Recovering from a lock-out

If a list shuts out every admin (the office changed providers, the VPN's exit
address moved), an operator with access to the server can get them back in.
Pick the first route that is available to you. The allowlist page links here
("Locked out? An operator can widen or clear the list from the server.",
then **Recovering from a lock-out**, which opens this section in a new tab).

### With a shell on the running release

Use `rpc`, not `eval`: the change has to reach the running application, clear
every node's copy and tell open pages.

See the list first (nothing is changed):

```sh
bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist()'
```

```text
The admin allowlist is on, with 2 entr(y/ies):
  198.51.100.0/24
  203.0.113.7/32
Nothing changed. Add add: "<address>" to widen it, or clear: true to turn it off.
```

Then either add the address the admins are at now, or turn the list off:

```sh
bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(add: "192.0.2.44")'
bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(clear: true)'
```

`org: "<slug>"` acts on a site other than the default one:
`KilnCMS.Release.admin_allowlist(org: "acme", clear: true)`.

- `add:` takes one address or range, in any spelling the console accepts, and
  only works on a list that is **on**. On a list that is off it is refused
  ("The admin allowlist is off on this site; adding would turn it on and lock
  out every admin on another network. Use the console to turn it on."): turning
  a list on from a shell would lock out every admin not on that one network.
- `clear: true` empties the list. On a list that is already off, with nothing
  waiting for confirmation, it says so and changes nothing.
- Either one drops a list waiting for confirmation (see "Confirming a change
  that narrows the list"), so it can't be confirmed afterwards. Listing the
  list also says when one is waiting ("A new list of 1 entr(y/ies) is waiting
  for an admin to confirm it, until ...").

So the command can only widen or empty a list; it cannot lock anyone out. It
runs as the server's own operator identity, not as a person, and records
**Admin allowlist changed from the server** (`admin_allowlist_overridden`, with
`change` `added` or `cleared` and the entry `count` after) in the site's
[security log](security-events.md). If that event cannot be written, the list
does not change. The change reaches every node at once.

`rpc` exits `0` whatever the call returns. A script that must fail on an error
matches the result:

```sh
bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.admin_allowlist(clear: true)'
```

### Without a shell: the kill switch

On a platform where you can set environment variables and restart but cannot
run `rpc`:

1. Set `KILN_ADMIN_ALLOWLIST_DISABLED=1` on every node and restart. The boot
   log warns that the server is not enforcing any site's admin allowlist.
2. Sign in from anywhere. The allowlist page shows "This server isn't enforcing
   the admin allowlist (KILN_ADMIN_ALLOWLIST_DISABLED is set). The list is
   saved but not applied."
3. Fix the list and save it. The lock-out check still applies, and a list that
   leaves out a network the saved one has still waits: select **Confirm new
   list**, or the old list comes back when the switch goes.
4. Check that the entries on the page are the ones you want and that no list
   is waiting for confirmation. Remove the variable and restart.

The switch turns the allowlist off for **every site** on the node, and it is
**not** recorded in any security log: it has no site and no person. Your
platform's record of environment changes is the only trail. Prefer `rpc` where
you can.

### Without a release: SQL

From a database console, empty the list:

```sql
UPDATE site_admin_allowlist
SET cidrs = '{}', pending_cidrs = NULL, pending_restrict_sign_in = NULL, pending_at = NULL
WHERE org_id = (SELECT id FROM organizations WHERE slug = 'acme');
```

The `pending_*` columns hold a list waiting for confirmation; clearing them
stops it from being confirmed afterwards. Each node sees the change within one
minute. You do not need to change `updated_at`.
Nothing is written to the security log, and open pages are not told.

## Try it on a development machine

Everything arrives from `127.0.0.1` on a laptop, and loopback cannot be listed,
so pretend to be behind a proxy. `TRUSTED_PROXIES` is read only by a
production build; in development set the same thing from IEx.

1. Start the server with `iex -S mix phx.server` and run:

   ```elixir
   Application.put_env(:kiln_cms, :trusted_proxies, ["127.0.0.1/32"])
   ```

2. Make your browser send `X-Forwarded-For: 203.0.113.7` on every request (a
   header-editing extension; under Playwright, `extraHTTPHeaders`). Sign in
   as an admin and open `/editor/admin-allowlist`. **Your address** reads
   `203.0.113.7`.
3. Enter `203.0.113.0/24` and select **Save**, then **Confirm new list**.
   Until you confirm, the list is off and both checks below answer `200`.
4. Check both sides with `curl`:

   ```sh
   curl -s -o /dev/null -w '%{http_code}\n' -H 'X-Forwarded-For: 203.0.113.7' http://localhost:4000/sign-in
   # 200
   curl -s -o /dev/null -w '%{http_code}\n' -H 'X-Forwarded-For: 198.51.100.1' http://localhost:4000/sign-in
   # 403
   ```

5. Turn the list off when you are done (**Turn off**), or run
   `KilnCMS.Release.admin_allowlist(clear: true)` in the same IEx session.

## What can go wrong

| You see | Meaning |
|---|---|
| "Not available from this network" on a network you expected to work | The address on that page is not on the list. Compare it with the entries. A dual-stack network may be using the other address family: add its IPv6 range or IPv4 address too. |
| Everyone is refused, including admins in the office | Kiln is probably seeing a proxy's address and the list holds the office address, or the reverse. Check `TRUSTED_PROXIES`, `TRUSTED_PROXY_HEADER` and `CLIENT_IP_HEADER`, then recover (see above). After an upgrade, a private hop may be missing from `TRUSTED_PROXIES`: private addresses must be listed too ([how to check](deploy-platforms.md#checking-what-kiln-sees)). |
| "Temporarily unavailable" (`503`) on the console and sign-in | The list could not be read. Check the database and the log line above. The public site is unaffected. |
| A console page reloads by itself every few minutes | The live connection can't see your address, so it is re-checked by a page load after 5 minutes (see "On Fly.io and DigitalOcean App Platform"). On Fly.io or App Platform, check that `CLIENT_IP_HEADER` is set and honoured (the log says so once if it is refused). |
| "Editing together isn't available from this network" after opening a document | The page's address is listed and its collaboration connection's is not. List both your IPv4 and your IPv6 address. On Fly.io or App Platform, check `CLIENT_IP_HEADER` as above. |
| A page loads, then turns into "The console can't connect from this network" | The page's address is listed and its live connection's is not. A dual-stack network may load the page over IPv4 and connect over IPv6. List both. On Fly.io or App Platform this can start with an upgrade, because since #2494 the live connection is judged on your own address there too. |
| "Kiln can't check this connection right now" | Kiln couldn't read the list, or the live connection can't see your address and a reload didn't help. Try again in a minute. If it stays, check the proxy settings above. |
| A notice "This page can't reconnect" on a page with unsaved text | The page has to be loaded again before it can connect: it was open for more than 5 minutes where the live connection can't see your address, or you have been signed out. Waiting doesn't help. Copy the text, then select **Reload the page**. |
| A member says they cannot sign in any more | Member sign-in is restricted too. Add their network, or clear **Also restrict sign-in** (see "Let members sign in from anywhere"). |
| A mobile app or a site front end gets `403` `network_not_allowed` from `/api/auth/sign_in` | Headless sign-in is restricted too. Clear **Also restrict sign-in**, or add the app's network. |
| An admin signs in from home and the console says "Not available from this network" | Expected with **Also restrict sign-in** off: sign-in is open, the console is not. |
| A security monitor gets `403` `network_not_allowed` from `/api/security/posture`, `/api/security/plugin-health` or `/api/security/plugin-health/check` | The monitoring endpoints are restricted too, whatever the key. Add the monitor's network to the list of the site whose host it calls. |
| "Saved, but not applied yet" after **Save** | The new list leaves out networks the current one allows. Select **Confirm new list** within 10 minutes (see "Confirming a change that narrows the list"). |
| "The new list doesn't include your current address, `<ip>`, so it can't be confirmed from here." | Your address changed between loading the page and confirming, which is what the confirmation is there to catch. The current list still applies. Confirm from a listed network, or discard the list and save one that includes this address. |
| "Kiln is seeing a proxy's address, not yours, so it can't tell whether the new list admits you." | The request to confirm carried a forwarding header that nothing is configured to trust. Fix the proxy settings (see "Behind a proxy"), then save the list again. |
| "The new list doesn't include `<ip>`, the address of this page's live connection, so confirming it would lock you out of the console." | Your network has both IPv4 and IPv6 and the new list has only one of them. Discard it, then save a list with both. |
| "The proxy in front of Kiln didn't say where this page's live connection comes from" | The page loaded normally, but its live connection came through a proxy that `TRUSTED_PROXIES` lists and whose header names no visitor. List only the proxies' own addresses, and check `TRUSTED_PROXY_HEADER` ([how to check](deploy-platforms.md#checking-what-kiln-sees)). |
| "Kiln couldn't check the address of this page's live connection." | The page was open too long, or the request did not come from it. Reload the page, then confirm again. |
| "The current list changed after the new one was saved, or Kiln was being upgraded at the time." | The new list was compared with a current list that is no longer in force. The current list still applies. Save the new list again, then confirm it. |
| **Confirm new list** is disabled | The new list doesn't include an address you are at. Confirm from a listed network, add your address and save again, or **Discard**. |
| "There is no pending list to confirm. It may have lapsed after 10 minutes: save it again." | The 10 minutes passed, or someone discarded it or confirmed it first. Save the list again. |
| "This needs the running application ... Run it against the live node with `bin/kiln_cms rpc '...'`, not `bin/kiln_cms eval`." | You used `eval`. Use `rpc` against the running release. |
| `rpc` says "No organization with slug ..." | The `org:` slug is wrong. Leave it out for the default site. |

## Things to know

- **Not in the API.** The list is not on JSON:API, GraphQL or MCP: an API key
  can neither read nor change it. Only a site admin, in the console, and the
  operator commands above.
- **Security log.** Saving the list records **Admin allowlist changed**
  (`admin_allowlist_changed`) with whether it is on, off or `pending`
  (waiting for confirmation), the number of entries, how many were added and
  removed, and whether sign-in is restricted (`sign_in`: `restricted` or
  `open`); never the entries themselves. Discarding a waiting list records the
  same event with `state` `discarded`. Confirming records **Admin allowlist
  confirmed** (`admin_allowlist_confirmed`), with the confirming admin as the
  person. A list that lapses records **Admin allowlist changed** once, with
  `state` `lapsed` and no person, whether the background job finds it or a
  later save, discard or server command clears it first. Refusals
  record **Refused outside the admin allowlist** (`admin_access_refused`),
  sampled at five per address per 15 minutes. See
  [security-events.md](security-events.md).
- **Metric.** `kiln_cms.admin_allowlist.refused.count`, tagged `surface` and
  `reason`; see [Observability](observability.md#admin-allowlist-refusals). No
  address is ever a tag or a log field.
- **Platform admins are not exempt.** The check runs before anyone is signed
  in. A platform admin on the default site's host is subject to that site's
  list.
- **Upgrading** adds a table, `site_admin_allowlist`; nothing changes until an
  admin saves a list. **Rolling back** to an earlier release leaves the table
  in place and turns the allowlist off without a word: the older release does
  not know about it. Upgrading to the release with **Also restrict sign-in**
  adds a column that defaults to on, so sign-in stays restricted; rolling back
  from it restricts sign-in again on every site that had turned it off.
  Upgrading to the release with confirmation (#2494) adds three empty columns
  (`pending_cidrs`, `pending_restrict_sign_in`, `pending_at`); rolling back
  from it ignores a list waiting for confirmation, and the current list keeps
  applying. Upgrading to the release that checks the live connection (#3941)
  adds one more empty column (`pending_active_hash`). A list that is waiting
  while you upgrade can't be confirmed afterwards: save it again. Lists that
  lapsed under an earlier release are recorded as lapsed at the first run of
  the background job, with that run's date.

See also the [threat model](threat-model.md#admin-allowlist-2248), the
[policy matrix](policy-matrix.md) and
[ADR 0019](decisions/0019-the-admin-allowlist-fails-closed-and-only-the-operator-lifts-it-from-outside.md).
