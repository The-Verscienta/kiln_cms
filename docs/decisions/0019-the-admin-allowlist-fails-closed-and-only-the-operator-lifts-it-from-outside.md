# 0019. The admin allowlist fails closed, and only the operator lifts it from outside

- **Status** — accepted (2026-11-08); amended 2026-11-10 by
  [#2493](https://github.com/The-Verscienta/kiln_cms/issues/2493) (a per-site
  "Also restrict sign-in" setting, see "Amendment"); amended 2026-12-18 by
  [#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494) (a narrowing
  save waits for a confirmation, and an API key can be bound to its own
  networks, see "Amendment (2026-12-18, #2494)"); amended 2026-12-26 by
  [#3941](https://github.com/The-Verscienta/kiln_cms/issues/3941) (what a
  confirmation checks, a recorded lapse, and what a refused collaboration
  connection does, see "Amendment (2026-12-26, #3941)"); amended 2026-12-31 by
  [#4093](https://github.com/The-Verscienta/kiln_cms/issues/4093) (what a refused
  live connection does, see "Amendment (2026-12-31, #4093)").
- **References** — [#2248](https://github.com/The-Verscienta/kiln_cms/issues/2248),
  following [#2242](https://github.com/The-Verscienta/kiln_cms/issues/2242)
  (the block list) and
  [ADR 0018](0018-a-site-may-only-lower-a-deployment-ceiling-refused-on-write-clamped-on-read.md).
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md).

## The problem

#2248 lets a site admin restrict the console and sign-in to listed networks
(`KilnCMS.CMS.SiteAdminAllowlist`, enforced by `KilnCMS.Security.AdminAllowlist`
and its HTTP and socket gates). It sits beside the block list of #2242 and
shares its matcher (`KilnCMS.Security.Cidr`), but the two answer opposite
questions, and almost every choice the block list made is wrong for this one:

- The block list **fails open**: an unreadable rule set lets requests through,
  so a database blip does not take a public site down.
- The block list applies to **every route**, by an endpoint plug.
- The block list asks "**block it anyway?**" when a rule would cover the admin.
- The block list's operator command can **remove** rules, which only ever
  widens access.

An allowlist that fails open turns itself off exactly when the database is
struggling, and one that silently drops a route is a hole nobody sees. A list
saved with no way back in is a site nobody can administer.

## Decision

- **It fails closed.** A list that cannot be read answers `503` on the gated
  routes and refuses gated socket joins, and the failure is not cached. The
  console and sign-in cannot work without the database anyway, so this costs
  nothing real; public delivery never reads the list.
- **Except where this node last saw "off".** A site the node last read as off
  stays off through a failed read, so a blip does not take down the console of
  every site that never turned the list on. That memory is per node, lasts a
  day and is **versioned** by the row's `updated_at`: every save sets it on
  every node to the saved list, and a read that began before a save cannot
  write the older list back after it. Last known "on", or nothing known, stays
  closed.
- **Gating is structural.** The HTTP gate is router pipelines, first in each
  gated `pipe_through`: `:admin_allowlist` and `:admin_allowlist_api` for the
  console's surface, `:sign_in_allowlist` and `:sign_in_allowlist_api` for
  sign-in's (since #2493); the socket gate acts for exactly the
  `live_session`s whose routes sit behind those pipelines, on the same
  surface, and is also declared on every LiveView
  module so a url-less join cannot skip it. Whether a route is gated is a fact
  on the route, and `admin_allowlist_routes_test.exs` pins the whole gated set,
  so a new console or sign-in route lands in or out deliberately. A path-prefix
  plug was rejected: `KilnCMSWeb.Surface` shows prefixes are ambiguous
  (`/api/auth/sign_in`, `/media`, `/:slug`).
- **The save refuses a list that excludes its author.** No "confirm anyway":
  the lock-out is immediate and total. (Since #2494 a save that narrows the
  list also waits for a confirmation from inside it; the refusal still runs
  first. See "Amendment (2026-12-18, #2494)".)
- **Break-glass can only widen or clear.** `KilnCMS.Release.admin_allowlist/1`
  runs `operator_override` as the `:operator` system actor. It adds one entry
  to a list that is **on**, or empties the list, and records
  `admin_allowlist_overridden` in the same transaction. Adding to a list that
  is off is refused, because it would turn the list on from a shell and lock
  out every admin on another network. An org admin is refused the action. For
  operators who cannot run `rpc`, `KILN_ADMIN_ALLOWLIST_DISABLED` stops a node
  enforcing any list; it is not a site setting and is not in any security log.
- **The site decides; there is no operator ceiling.** By ADR 0018's test, a
  looser allowlist costs only the site that chose it, so the operator's levers
  are ways back in, not a ceiling.
- **Members' sign-in is gated too, by default.** The sign-in routes are shared
  by admins and members, and refusing after the password check would tell an
  outsider both that the password was right and that the account is
  privileged. The headless `POST /api/auth/sign_in` is gated for the same
  reason: it exchanges a password for a token with the account's full role.
  Since #2493 a site may turn this off; see "Amendment".
- **Rolling back turns the control off.** An older release does not know the
  table. This is said in the upgrade notes rather than prevented: preventing it
  would mean a contract migration that refuses to run backwards, for a setting
  that is off on most sites.

## Amendment (2026-11-10, #2493): "Also restrict sign-in"

Gating members' sign-in was a default chosen without an owner decision, and it
locks every member, and every SPA or mobile app that signs members in, out of
unlisted networks. The owner chose a per-site setting:

- **`restrict_sign_in` on `SiteAdminAllowlist`, on by default.** The migration
  adds the column with `DEFAULT true`, so every existing list keeps gating
  sign-in after an upgrade, and a rollback restricts sign-in again.
- **Turned off, sign-in opens and the console does not.** The gates ask for a
  surface, `:console` or `:sign_in`; the cached and broadcast value carries the
  whole setting (`{:console_only, cidrs}` when sign-in is open), and
  `KilnCMS.Security.AdminAllowlist.for_surface/2` projects it per gate. A value
  that reaches `verdict/2` unprojected is judged as the console would judge
  it, so a mistake fails closed.
- **The headless door follows the same setting.** `POST /api/auth/sign_in*`
  sits behind `:sign_in_allowlist_api`. A separate setting for it was rejected:
  a site that lets members sign in on its pages but not through its own app
  is not a real need, and a second checkbox is one more way to leave a door
  open by mistake.
- **What it gives up, said where it is chosen.** With sign-in open, the
  password check is no longer behind the list: an outsider learns whether a
  password is right, and an admin's password yields a full-role token that
  JSON:API, GraphQL and MCP accept from anywhere (they were never gated). The
  console page says so and recommends two-factor sign-in; the console itself,
  `/setup`, `/ws/collab` and the security posture stay behind the list.
- **Only those who manage the list change it.** It is an attribute of the same
  resource, written by the same `:save`, under the same org-admin policy, and
  audited in the same `admin_allowlist_changed` event (`sign_in`: `restricted`
  or `open`).

Option 2 of #2493, gating sign-in only on the console host when
`KILN_CONSOLE_HOST` is set, was not chosen: it helps only deployments that
split the hosts, and decides by deployment shape what is a site's choice.

## Amendment (2026-12-18, #2494): confirm or roll back

The lock-out refusal checks the address the saver is at now. It cannot foresee
a NAT or egress pool, a VPN or a corporate proxy that sends the next request
from another address, and on such a network the saver's own next page load is
refused. The owner approved amending "no confirm anyway" (2026-11-29) into the
router-firewall pattern:

- **A save that narrows the list is held as pending.** Narrowing is decided by
  `KilnCMS.Security.AdminAllowlist.narrowing?/2`: turning the list on, turning
  "Also restrict sign-in" on while it is on, or leaving out any active entry
  (each active entry must sit inside one new entry, `Cidr.covers?/2`: a split
  range counts as narrowing, which errs towards asking). A mixed add/remove
  save is held whole. Turning the list off and widening it apply at once, and
  drop a pending list. The lock-out refusal still runs first, on the new list.
- **Pending lives beside the active list, never in it.** Three nullable
  columns on `site_admin_allowlist` (`pending_cidrs`,
  `pending_restrict_sign_in`, `pending_at`). The gates, the cache and the
  broadcasts read only the active columns, so a pending list is never
  enforced and never cached.
- **It lapses on read, after a fixed 10 minutes.** `SiteAdminAllowlist.pending/2`
  compares `pending_at` with the clock. No job reverts it, because nothing was
  applied, so a lagging worker can never leave a lock-out in force. A lapse
  records no event (a sweep that records one is a possible follow-up). A new
  save while one is pending replaces it and restarts the window.
- **Confirmation is an explicit HTTP request.** `POST
  /editor/admin-allowlist/confirm`, behind the `:admin_allowlist` pipeline (so
  the active list admits it), checks the request's own address against the
  pending list. Not a LiveView event: the gate's next check is an HTTP request,
  and the button is a person's decision, which an automatic "next request
  confirms" cannot tell apart from a visitor in the same office. The request
  carries the `pending_at` of the list the page showed, so a list another admin
  saved in between is not confirmed unseen. Any org admin may confirm; the
  confirmer is the actor of `admin_allowlist_confirmed` (counts only). The
  page also offers **Discard**, which records `admin_allowlist_changed` with
  `state: "discarded"`.
- **Confirming is a write like a save.** It busts the cached list on every
  node and sets the last-known value, as every write to the row does.
- **The operator's levers act on the active list and drop a pending one.**
  `KilnCMS.Release.admin_allowlist/1` (`add:` or `clear:`, `clear:` also on a
  list that is off with one pending) clears the pending columns, so a list an
  operator lifted is not one click from narrowing again.
  `KILN_ADMIN_ALLOWLIST_DISABLED` ignores the whole row, pending included.
- **Rolling back ignores pending.** An older release does not know the
  columns and enforces the active list, which is what this one enforces too:
  it fails safe.

### A key's own networks (#2494, part 2)

The follow-up below ("a per-API-key address allowlist") is done in the same
issue. It is not part of the admin allowlist: a key's networks describe the
server that uses the key, not where its admins sit, and they gate the key, not
the console.

- **`allowed_cidrs` on `api_keys`**, an array of canonical entries, empty by
  default (the key works from anywhere). Fixed when the key is minted, like its
  scope; `:rotate` copies it. Entries follow `Cidr.allowable/1`, at most 100.
- **Checked where a key is verified**, before it is remembered or counted as
  used: `KilnCMSWeb.Plugs.ApiKeyAuth.verify_key/3` (every HTTP surface),
  `POST /api/keys/rotate`, and the `/ws/bridge` handshake. A refusal is the
  `401` an unknown key gets, so the answer says nothing about the key, plus a
  throttled `api_key_network_refused` (no alert kind of its own).
- **The bridge socket checks once, at connect**, with
  `ClientIp.socket_client/2`. An address the socket cannot see (no platform
  header on the request while `CLIENT_IP_HEADER` is honoured) refuses a bound
  key: it fails closed. With neither `CLIENT_IP_HEADER` nor `TRUSTED_PROXIES`
  in effect the address is the peer's, as over HTTP: behind a proxy a bound key
  is refused unless its networks include the proxy (corrected in #3942).
- **Rolling back fails open.** An older release does not know the column, so a
  bound key works from anywhere again. The upgrade notes say so; an operator
  who relies on the binding should revoke such keys before rolling back.

## Amendment (2026-12-26, #3941): a stricter confirmation, a recorded lapse, a reload for collaboration

- **Narrowing is judged on what the entries cover together.** The rule above
  (each active entry inside one new entry) held a split range for a
  confirmation it did not need. `Cidr.union_covers?/2` walks the new entries in
  order across the active range; any gap, and any doubt, is narrowing.
- **A confirmation checks the live connection too.** The confirming request
  sees its own address only, and the console judges a page on its socket's
  address as well: on a network with IPv4 and IPv6 a confirmed list could admit
  the first and lock out the second. The page's own process signs what it saw
  (`KilnCMSWeb.AdminAllowlistConfirmation`), bound to the person, the site and
  the pending list's `pending_at`, for as long as a pending list lives. A
  missing, expired, forged or borrowed token refuses the confirm. A socket that
  cannot see its client signs that, and the request's address decides alone, as
  it does for the gate. A script passes `socket_ip` itself.
- **A confirmation applies only over the list it was judged against.**
  `pending_active_hash` holds a hash of the active entries, the sign-in
  setting and `pending_at`. A mismatch refuses, and so does an empty column: a
  list saved by a release without it has to be saved again. The hash includes
  `pending_at` because such a release replaces the pending list and leaves the
  column as it was.
- **A lapse is recorded.** Lapsing is still decided on read. A sweep every 5
  minutes (`KilnCMS.Security.AdminAllowlistLapseWorker`) clears the columns
  under the row's lock and records `admin_allowlist_changed` with `state:
  "lapsed"` and no actor. A save, a discard or the operator's override that
  finds a lapsed list records it in the same way, so whichever comes first
  records it, once.
- **A refused collaboration connection reloads the page, on every refusal**
  (owner, 2026-12-26, option (a)). This replaces the ruling of 2026-11-29,
  which reloaded only for a stale stamp and otherwise fell back to editing
  alone. That fallback hid the reason: the person went on typing in a console
  the list no longer admitted them to, with only a notice that the others were
  not there. "Every" includes a list that could not be read, which `/live`
  treats the same way.
  - The connect is accepted only to carry the reason, because a handshake that
    is refused outright looks to a browser like a network fault. Every join
    answers `network refused`, nothing is served, and the socket closes itself
    after 10 seconds.
  - **It does not loop.** The reload can be admitted while the socket is
    refused again. The tab remembers its reload in `sessionStorage` for 5
    minutes, and a second refusal in that time goes to
    `/editor/collaboration-refused`, which reloads nothing. A browser that
    keeps no storage goes there at once.
  - **It saves text first.** Text the room never confirmed goes into the
    page's own form, and unsaved changes get up to 10 seconds to be saved.
    After that the browser's own "unsaved changes" question decides. It is
    skipped for this reload alone, and only when all the page holds is text the
    room confirmed and another editor saves. While it goes, the page takes no
    typing, however slow the server is. When another editor saved meanwhile, the optimistic lock refuses the save and the
    page stays, behind the conflict banner, until the person settles it:
    writing over the other's text, or leaving with this one's unsaved, is not
    the page's to choose. The room does not get
    that text, so its next checkpoint can write over the save, which then
    stays in the version history: the known race of a tab that edits alone
    (#3387), not a new one.
  - **A socket that cannot see its client uses the page's stamp**, carried in
    the collab token, under the rule `/live` has: for the same site, for five
    minutes. Without it, such a deployment (a proxy that sends only
    `Forwarded:`, a request without the platform's header) would go to the
    refusal page on every document, where it used to edit alone. A socket that
    does see its client never consults the stamp. This builds item 3 of #2494,
    which [ADR 0115](0115-the-endpoint-copies-a-trusted-platform-client-address-header-into-an-app-owned-x-header-that-sockets-read-and-clients-can-never-set.md)
    had set aside.

## Amendment (2026-12-31, #4093): a refused live connection settles too

- **The join is answered with a redirect, not an error.** A refused `/live` join
  raised a 403, which LiveView turns into one reload that ends on the generic
  "Access denied". Now it halts the mount with a redirect to
  `/editor/connection-refused`, a static page beside the collaboration one that
  names the cause. The answer also tells the browser which refusal it is: a
  block, a spent join budget and an unknown host keep the 403.
- **A page with unsaved text stays** (owner, 2026-12-31). It says why, keeps the
  text, and connects again after waits that grow to about 20 seconds, on a new
  connection each time because the address belongs to the connection. An
  admitted one saves as after any drop, and what finds no place on the page that
  comes back is said to be lost. So is what the page would have to put over a value
  changed on the server meanwhile: the next save would undo that change. Text the collaboration room has not
  confirmed counts as unsaved, and a refused collaboration connection waits for
  the page. There is no way to save past the gate and no draft in the browser's
  storage: the first would be a write from an address the list refuses, and the
  second leaves a site's text on the device.
- **A page whose stamp is what failed reloads once.** The stamp ran out where the
  socket can't see its client, or it is for an address no longer listed while the
  socket's own is. The page loads again for a new one, at most once in 5 minutes
  per tab, as for collaboration. With unsaved text it asks the person to copy it
  and reload, since no retry can renew a stamp. It does the same when the server
  answers a held page with another redirect, to sign in for example.
- **Not covered.** A list change that excludes an open page still sends it to
  `/editor` by a full load. What is typed to sign in or to search, and a
  password, never holds a page. A form that sends each change counts as
  unsaved once it is typed into, saved or not: the browser can't tell, and
  staying costs less than losing text.

## Considered and rejected

- **Fail open, like the block list.** The control would vanish under load, the
  case #564 warns about.
- **Fail closed always, with no last-known value.** One failed read on a busy
  node would answer `503` on the console and sign-in of every site, including
  the many with no list.
- **A loopback or platform-admin exemption.** Behind an undeclared same-host
  proxy every request is `127.0.0.1`, so a loopback exemption admits the whole
  internet; and a platform-admin exemption makes a stolen platform credential
  the bypass. The gate runs before anyone is known in any case.
- **An `allow` kind on the block list's table.** Opposite failure modes,
  opposite scopes and a whole-list lock-out check would share one cache and one
  set of rows.
- **Checking only at sign-in, or only over HTTP.** A cookie carried to another
  network would keep the console, and the password form's socket would let an
  outsider test passwords.

## Follow-ups

- ~~A per-API-key address allowlist~~: done in #2494 (see "A key's own
  networks").
- ~~Two-step activation~~: done in #2494 (see its amendment).
- Record a pending list that lapsed, from a sweep.
