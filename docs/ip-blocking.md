# Blocking addresses

A site admin can refuse requests from an IP address or a range of addresses
(#2242). Use it when one source is hammering a site, scraping it, or probing it,
and you want it turned away without touching a firewall.

The list belongs to one site (organization): a block on one site does not apply to
another site on the same installation.

## What it covers, and what it does not

A blocked address gets a bare `403` with an empty body. The response does not say
a block list exists or which rule matched.

| Covered | Not covered |
|---|---|
| Every dynamic route: public pages, the JSON:API, GraphQL and REST APIs, MCP, forms, sign-in, the console | Static assets and `/uploads/*` |
| The LiveView socket (`/live`, websocket and long-poll): a blocked address is not let into any page that connects | Loopback (`127.0.0.0/8`, `::1`): never blocked |
| `/ws/gql`, `/ws/collab` and `/ws/bridge`: the handshake is refused | `/up` and `/ready`: a block must not take a site's health probes down |

With `TRUSTED_PROXY_HEADER=forwarded`, a block covers page and API requests but not
the sockets in the last two rows. A socket isn't given the `Forwarded` header, so Kiln
sees your proxy's address there, not the visitor's. Refuse the address at the proxy as
well, or have the proxy send `X-Forwarded-For`
([environment-variables.md](environment-variables.md)).

Static assets and uploads are served before the request is matched to a site, so
they cannot be blocked per site. If you need those refused too, add the rule at
your CDN, reverse proxy or firewall.

### What a refusal tells your admins

A refusal by a rule an admin added raises the site's `blocked_ip`
[security alert](security-alerts.md#blocked-addresses-raise-one-alert-per-window),
on by default: the site's admins get one alert per 15 minutes naming the rule
that matched ("A blocked address was refused (rule 203.0.113.0/24)"), then a
summary of how many client networks were refused. A refusal by a temporary
rule the [scanner guard](#block-scanners-automatically) added raises no alert
(see [Watching it](#watching-it)). Refusals are also written to
the [security log](security-events.md) as `ip_block_refused`, sampled to one
per client network per 15 minutes, with the rule and the surface and **without
the address**. To stop the alerts, untick **Requests from blocked addresses**
on **Security alerts** (`/editor/security-alerts`); the log entries continue. Why the list
fails open, covers dynamic routes only and logs no address is argued in
[ADR 0026](decisions/0026-the-ip-block-list-fails-open-and-covers-dynamic-routes-only.md);
how the alert is thinned out and who hears it, in
[ADR 0027](decisions/0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md).

## Block an address or range

You need the admin role. An editor does not see the page.

1. Open **Blocked addresses** under **Sign-in & access** in the console
   sidebar, or go to `/editor/ip-blocks`.
2. Under **Address or range**, type an IPv4 or IPv6 address, with an optional
   `/prefix`: `203.0.113.7`, `203.0.113.0/24`, `2001:db8::/32`. A bare address
   blocks just that address.
3. Optionally fill **Note** (why it was blocked) and **Expires (UTC)**. Leave the
   expiry empty to block until you remove it.
4. Select **Block**. You see "Address blocked." and the rule appears under
   **Current blocks**.

Requests from that address are refused from then on, on every node, within moments
(see "How fast a change takes effect").

To lift a block, select **Remove** beside it and confirm "Stop blocking ...?". You
see "Block removed." A rule cannot be edited: remove it and add another.

### Rules the form refuses

The messages are shown in the console language (English, Spanish, French).

| Message | Meaning |
|---|---|
| Enter an IP address or a range like 203.0.113.0/24. | Not an address. Leading zeros in an octet (`010.0.0.1`) and spaces inside are refused. |
| That range is too broad: use at least /8 for IPv4 or /16 for IPv6. | One keystroke must not block most of the internet. `0.0.0.0/0` and `::/0` land here. |
| A range must not include loopback (127.0.0.0/8 or ::1). | Probes and local tooling arrive from loopback. |
| That range is already blocked. | The same range is already on the list (see below). That includes an active automatic rule the scanner guard added: to make it permanent, **Remove** the automatic rule first, then add yours. |
| The expiry must be in the future. | The expiry is not later than now. |
| The expiry is not a valid date and time. | The expiry could not be read. |

Every rule is stored in one spelling: host bits are cleared (`10.1.2.3/8` becomes
`10.0.0.0/8`), IPv6 is compressed, and an IPv4-mapped IPv6 range is stored as the
IPv4 range it means. So `10.0.0.0/8` and `10.1.2.3/8` are the same rule.

### Blocking yourself

If the range includes the address the console sees you at, or the console cannot
tell what your address is, the page stops with **This block may lock you out.**
and the range and your address. **Block it anyway** adds it; **Cancel** does not.
Think twice: the next request from you gets the empty `403`.

### Behind a proxy

When a site runs behind a reverse proxy, the address Kiln sees is the proxy's
unless the proxy is declared. Set `TRUSTED_PROXIES` (or, on Fly.io, Railway and
DigitalOcean, `CLIENT_IP_HEADER`); see [Environment variables](environment-variables.md).
List every hop, private addresses included, but only the proxies' own
addresses, and name the header your proxy
writes in `TRUSTED_PROXY_HEADER` if it isn't `X-Forwarded-For`
([Behind your own proxy](deploy-platforms.md#behind-your-own-proxy)).
Without it, a rule matches the proxy's address: blocking "the abuser" blocks every
visitor. When a forwarded request arrives with neither set, or from an address
`TRUSTED_PROXIES` doesn't list, the page shows
**Visitor addresses may be your proxy's.** and the self-block check cannot be
trusted. Fix that before adding rules.

### With no proxy in front

If visitors connect to Kiln directly, say so:

```sh
TRUSTED_PROXIES=none
```

Kiln then takes the address that connected as the visitor's, whatever headers
the request carries. Without it, Kiln can't tell a visitor who sends
`X-Forwarded-For` from a proxy nobody declared, so
[smart 404 blocking](#block-scanners-automatically) skips such requests. While
that blocking is on and `TRUSTED_PROXIES` is unset, the page says so under
**Automatic blocking skips some requests.** It shows the same notice when the
list can't be read, or when `CLIENT_IP_HEADER` is set but refused and no list is
in effect.

**A CDN or load balancer is a proxy, even when it has a public address.** Don't
use `none` behind one: every visitor arrives from its address, so their 404s add
up, and Kiln can block that address and with it the site. List its addresses
instead. Kiln never blocks a private or loopback address automatically, and logs
one warning when a request with a forwarding header arrives from one under
`none`, but it can't recognize a proxy with a public address.

## Block scanners automatically

Probes arrive as a burst of 404s: `/wp-login.php`, `/.env`, `/.git/config`, a
thousand guessed slugs. With smart 404 blocking on (#2253), Kiln adds a
temporary rule for such an address by itself, so you do not have to find it in
the logs. It is **off by default** and changes nothing until you turn it on.

### Turn it on

You need to set an environment variable on the deployment, so this is an
operator task. The admin console has no switch for it.

1. Set `KILN_SCANNER_BLOCKING=1` in the environment of every node and restart
   (the variables are read at boot; see
   [Environment variables](environment-variables.md#smart-404-blocking-2253)).
   Set `TRUSTED_PROXIES` first, whichever applies:
   - **Behind a reverse proxy**, to its addresses (see
     [Behind a proxy](#behind-a-proxy)). Without it Kiln sees the proxy's address
     and never counts the request, so nothing is blocked, which is safe but
     pointless.
   - **With no proxy, load balancer or CDN in front**, to `none` (see
     [With no proxy in front](#with-no-proxy-in-front)). Without it a scanner is
     not counted when it sends a forwarding header.
2. Optionally tune the limits. The defaults are 60 misses per 10 minutes
   (`KILN_SCANNER_BLOCKING_THRESHOLD`, `KILN_SCANNER_BLOCKING_WINDOW_MINUTES`),
   5 hits on bait paths in the same window (`KILN_SCANNER_BLOCKING_BAIT_THRESHOLD`)
   and a block of 60 minutes (`KILN_SCANNER_BLOCKING_BLOCK_MINUTES`).
3. Check it works from a machine that is not on a private network, is not
   your proxy, and has not signed in to the site in the last 24 hours (a
   recent sign-in from the address prevents the block): request
   `/wp-login.php` six times with a plain client such as `curl`. Then, from
   the machine you use for the console, open `/editor/ip-blocks`. Under
   **Current blocks** you see the test machine's address (an IPv6 address as
   its `/64`) with an **Automatic** badge, the note **Automatic: scanner
   404s** and an expiry an hour away. Further requests from it, the console
   included, get the empty `403`.
   Admins can also see **Address blocked automatically** in the
   [security log](security-events.md).
4. Remove your test block: select **Remove** beside it.

Bait paths only trip the guard if the 404 reaches the content controller. A
path your own site serves, or one that a redirect covers, is not a miss.

Example of a tuned configuration for a site that sees heavy scanning:

```sh
KILN_SCANNER_BLOCKING=1
KILN_SCANNER_BLOCKING_THRESHOLD=30
KILN_SCANNER_BLOCKING_BAIT_THRESHOLD=3
KILN_SCANNER_BLOCKING_BLOCK_MINUTES=240
```

The list of bait paths is code config only (no environment variable). Set it in
an overlay's `config/config.exs`; it **replaces** the built-in list, which holds
paths such as `/wp-login.php`, `/xmlrpc.php`, `/.env`, `/.git`, `/phpmyadmin`
and `/cgi-bin`:

```elixir
config :kiln_cms, :scanner_blocking,
  bait_paths: ["/wp-login.php", "/.env", "/internal-probe"]
```

A path matches case-insensitively, exactly or as a directory prefix
(`/.git` matches `/.git/config`). Include only paths your sites never serve.

**After a WordPress migration.** `/wp-includes` is not a bait path by default.
Imported WordPress content often still points at scripts, styles and images
under `/wp-includes/`, and a visitor's browser asks for them on every page
view. Those 404s are ordinary misses (see
[Requests that carry browser headers](#requests-that-carry-browser-headers)),
and the **404s** tab under **Redirects** does not list them, because it leaves
out `/wp-includes` paths as probe noise. Fix them in the content. If your
overlay sets `bait_paths` and that list includes `/wp-includes`, remove it
from the list on a migrated site: a list you set replaces the built-in one,
so it is kept as you wrote it.

### What counts, and what never does

Every miss on public content delivery counts toward the miss threshold, once
the client has used up its allowance if it has one (see
[Requests that carry browser headers](#requests-that-carry-browser-headers));
a miss on a bait path also counts toward the stricter bait threshold. A threshold is
crossed when the count for the address goes past it inside the window: with
the defaults, the 61st miss or the 6th bait-path hit within the same window. The window
is **fixed**, aligned to the clock, not sliding: a burst that straddles a
boundary is split across two windows and may need to be larger to trip.

Never counted, so a person or a service is not blocked by mistake:

- Anything other than a `GET` or `HEAD` request, a signed-in visitor, and any
  404 that is not a public page: API, media and static files are not counted,
  and neither is a path a redirect handles.
- Loopback, private (RFC 1918), unique-local, link-local and CGNAT
  (`100.64.0.0/10`) addresses, and any range in `TRUSTED_PROXIES`.
- A request with a forwarding header (`X-Forwarded-For` and similar) that no
  proxy in `TRUSTED_PROXIES` vouches for, or whose proxy didn't say who the
  visitor is: the address is then the proxy's. With `TRUSTED_PROXIES=none` there
  is no proxy, so the request counts against the address that connected (unless
  `CLIENT_IP_HEADER` is set but refused, which contradicts it).
- An address already on the block list.
- For the **miss threshold only**, a client whose `User-Agent` names a search
  engine (Googlebot, Google-InspectionTool, Storebot-Google, Bingbot,
  DuckDuckBot, Applebot, YandexBot, Baiduspider, SeznamBot, MojeekBot)
  and no AI crawler, unless crawler verification has proven the claim false (see
  [Verified search engines](bot-budgets.md#verified-search-engines)). A claim
  still being checked, or whose lookup could not start, keeps the exemption,
  so a real crawler's first misses from a new address never count, except
  from an IPv6 `/64` that has recently given itself away (below). An
  address inside the engine's fresh
  [published IP list](bot-budgets.md#published-ip-ranges) is verified and
  exempt.
  DuckDuckBot has no DNS check, so DuckDuckGo's published list (IPv4 only)
  is the only outside evidence about its claims:
  - **From an IPv4 address outside DuckDuckGo's fresh list** (#2852): the
    claim keeps the exemption for a day, because the list may simply not
    name a new crawler address yet. It is counted once the address is still
    outside a list fetched at least 24 hours after this installation first
    saw it miss; with the 6-hourly fetch, that is 24 to 30 hours after its
    first miss. The first sighting is kept in the database, so a deploy,
    a restart or another server does not start the day again; rotating
    `SECRET_KEY_BASE` does, once, because the address is stored only as an
    HMAC keyed from it (#3501). It lapses 48 hours after the address's last
    miss, and the next miss starts a new day. One IPv4 `/16` can start at
    most 256 of these days at a time: a further address in a `/16` that
    already has 256 live sightings starts on the earliest of them instead of
    a fresh day (#3504), so spreading a spoofed claim across a network does
    not buy a day per address.
  - **When no list can answer**, the client's own misses decide. That is
    every IPv6 address (#3450), and an IPv4 address while the list was never
    fetched, is stale, is turned off (`KILN_CRAWLER_RANGES=false`) or holds
    no IPv4 range (#3503). Each client (an IPv4 address, or an IPv6 `/64`)
    gets `threshold` such DuckDuckBot misses a window free. After that, each
    one counts toward the miss threshold like any other miss. A client
    sending only these is blocked on miss `2 × threshold + 1` of a window
    (121 with the defaults); one that also sends misses that count is
    blocked sooner. In a marked `/64` (below) they count from the first. A
    real DuckDuckBot on IPv4 is tallied the same way for as long as no list
    can answer, so let the nodes
    [fetch the lists](bot-budgets.md#check-that-a-node-can-verify-crawlers)
    if you turn the guard on.

  A real DuckDuckBot on an address DuckDuckGo has just added is not blocked
  for the list's lag: the vendor's next list names it within the day. [ADR
  0095](decisions/0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md) records why. When DNS gives no answer
  (#2588):
  - **No answer to the reverse (PTR) query**: the claim keeps the exemption
    only while this node's resolver is itself failing. While the resolver
    answers other lookups, the silence is the address's own reverse zone,
    which a scanner can leave silent on purpose, so its misses count. To
    tell the two apart, when the guard meets such a claim and no lookup on
    this node has had its reverse query answered in the last minute, the node sends
    one PTR query for `8.8.8.8`, never a visitor's address, at most once a minute;
    if that goes unanswered too, the resolver is failing and the exemption
    stays. Until such a query has found the resolver
    failing, misses count. [ADR 0054](decisions/0054-in-crawler-verification-a-silence-the-claimant-controls-counts-against-it-and-one-the-vendor-controls-does-not.md) records why.
  - **No answer to the forward (A or AAAA) query** for one of the engine's
    documented crawl hosts, when that query had its full one-second budget:
    the claim keeps the exemption, even in a marked `/64`. That silence is in
    the engine's zone, which the address's owner does not control. (A forward
    query cut short because the lookup ran out of time is read like an
    unanswered PTR query, above. If the slow reverse answer did arrive, it is
    evidence that the resolver works, so the claim usually counts for the
    minute after its lookup, #2840.) The crawl hosts are names under
    `spider.yandex.com` (Yandex), under `crawl.baidu.com` or `crawl.baidu.jp`
    (Baidu), and `fulltextrobot-<label>.seznam.cz` (Seznam, a single label
    before `seznam.cz`). For Google, Bing, Apple and Mojeek they are any name that
    [verification accepts](bot-budgets.md#verified-search-engines).
  - **No answer to the forward query for any other name under the engine's
    domain** (`host.yandex.net`, say): read like an unanswered PTR query,
    above (#3451). Its misses count unless this node's resolver is itself
    failing. The answer to its own reverse query is evidence that the resolver
    works, so they count for at least the minute after the lookup (#2840).
    Yandex's, Baidu's and Seznam's domains hold far more than their
    crawlers, so someone else can be delegated a name there and leave it
    unanswered on purpose. The name is only used to read a lookup that got no
    answer: one that resolves back to the address is verified and exempt
    whether or not it is a crawl host.

  **Over IPv6, one address's failed lookup ends the exemption for the whole
  `/64` (#2838).** The guard counts an IPv6 client as its `/64`, so a scanner
  could otherwise send each request from a new address in it and be judged,
  every time, before that address's lookup had finished. When a lookup
  proves an address's claim false, the node marks the address's `/64` for an
  hour. It also does so when, while its resolver answers others, the reverse
  query gets no answer, or the forward query gets none for a name that is not
  one of the engine's documented crawl hosts (#3451). From then on, a claim from that `/64` that DNS has not proven
  (still being checked, not started, or DuckDuckBot, which has no DNS check,
  in or out of its list) counts like any other client, with no free misses.
  A claim DNS has verified stays exempt in a marked `/64`. A verified lookup clears a mark left by an unanswered
  query, so one timeout for a real crawler does not outlast its next
  verified address; a mark left by a proven-false claim stays until it
  expires. A lookup whose reverse query was answered, and whose forward query
  got no answer for a name that is not a documented crawl host or was cut
  short by a slow reverse answer, marks even if the node had taken its
  resolver to be failing: the reverse answer shows it works (#2840), even when the
  forward query used up the lookup's time (#4013). A lookup that could not start (the
  node is busy, the network
  used its lookup budget) marks nothing. Each node keeps its own marks, and
  only while the guard is on; IPv4 addresses have no marks. The hour is
  `:network_mark_ttl_ms` in `config :kiln_cms, KilnCMS.CrawlerVerification`
  (code config only, no environment variable; each new mark restarts it).
  [ADR 0086](decisions/0086-an-ipv6-64-that-produced-claimant-controlled-negative-evidence-loses-the-404-exemption-for-unproven-claims.md)
  records why.

  With `KILN_CRAWLER_VERIFICATION=false` the names Googlebot,
  Storebot-Google, Bingbot, DuckDuckBot, Applebot, YandexBot, Baiduspider,
  SeznamBot and MojeekBot in the user agent are enough. **Bait paths count for everyone**: no crawler has a reason to ask
  for one. The one exception is a bait-path request whose `Sec-Fetch-Site`
  says another site's page made it (below).

### Requests that carry browser headers

A request *carries browser headers* when it has `Sec-Fetch-Mode` or
`Sec-Fetch-Dest`, or a `Sec-Fetch-Site` other than `none` or `same-origin`.
Browsers send these Fetch Metadata headers; any other client can send them
too, with any value, so Kiln never lets them decide whether a miss counts.
They only give the client a little room:

- **An ordinary miss** from such a request, whose `User-Agent` names no search
  engine, is free while the client's allowance lasts: `threshold` misses per
  window (60 per 10 minutes by default). Past it, each one counts toward the
  miss threshold like any other miss. A client sending only these is blocked
  on miss `2 × threshold + 1` of a window (121 with the defaults); one that
  also sends misses that count is blocked sooner. The allowance is there to
  absorb a page's stale links and broken images.
- **The allowance is per client** (an IPv4 address, or an IPv6 `/64`), and it
  is the same allowance the DuckDuckBot claims above draw on when no list can
  answer. A client that sends both kinds of request gets one allowance, not
  two.
- **A bait-path request counts toward the bait threshold** whether or not it
  carries these headers, except when its `Sec-Fetch-Site` is `cross-site` or
  `same-site`: another site's page asked for it, so it is treated as an
  ordinary miss from a browser (the allowance first, then the miss
  threshold).
- **A search-engine claim keeps its own rules.** A claim verification has
  proven false gets no allowance for its headers and counts from its first
  miss; a verified claim stays exempt from the miss threshold (not from bait
  paths); with `KILN_CRAWLER_VERIFICATION=false`, the engine's name is
  enough, as above.

When the request that tripped a block carried browser headers, the
`ip_auto_blocked` event in the [security log](security-events.md) carries
`fetch_metadata: true`. It is what the client sent, not proof of a browser.
[ADR 0113](decisions/0113-browser-fetch-metadata-sizes-a-404-allowance-and-never-exempts-a-request-from-the-scanner-guard.md)
records why the headers buy an allowance and not an exemption.

### How a visitor can end up blocked

The guard counts addresses, not people, so a person can be blocked for
requests they did not choose to make:

- **A page elsewhere** that links to or embeds many missing paths on your site
  makes each visitor's browser request them. A visitor whose address sends
  more than `2 × threshold` such misses in one window is blocked like a
  scanner.
- **A shared public address** (a mobile carrier's NAT, an office or campus
  gateway) is one client: everyone behind it adds to the same count, and a
  block on it refuses all of them.
- **Signed-in staff are not exempt from a block.** A signed-in visitor's own
  requests never count, but once the address is blocked, every request from
  it gets the empty `403`, the console included. A successful sign-in from
  the address in the last 24 hours prevents the block at the moment of the
  trip.

To let them back in, an admin on another network opens `/editor/ip-blocks`,
finds the rule with the note **Automatic: scanner 404s**, and selects
**Remove**. If no admin can reach the console, an operator uses the commands in
[Recovering from a lock-out](#recovering-from-a-lock-out). Otherwise the block
ends by itself after `KILN_SCANNER_BLOCKING_BLOCK_MINUTES`. If it keeps
happening to the same visitors, look for `fetch_metadata: true` on the
`ip_auto_blocked` events, find the page sending them, and redirect or serve
the paths it asks for.

Link-preview fetchers (`facebookexternalhit`, `Twitterbot`, `LinkedInBot`) and
Yahoo's `Slurp` are **not** exempt, since #2254: anyone can claim to be one,
and there is nothing to check them against. A site whose shared links often
point at pages that 404 can see a preview fetcher's address blocked; remove the
block on `/editor/ip-blocks` and fix or redirect the links.

An IPv6 client is counted and blocked as its `/64`, because a host can rotate
through its whole prefix. For the same reason, a search-engine claim from a
`/64` where another address recently failed its lookup is counted until DNS
verifies it (above). IPv4 is blocked as a single address.

At the moment of a trip the block is skipped if the address has a successful
sign-in on this site in the last 24 hours: someone behind a shared address who
can sign in is not a scanner.

### How a block behaves

- It is an ordinary rule with the note **Automatic: scanner 404s** and an
  expiry, so it shows on `/editor/ip-blocks`, takes effect like any other (see
  "How fast a change takes effect") and ends by itself after
  `KILN_SCANNER_BLOCKING_BLOCK_MINUTES`.
- The console knows a rule is automatic from its actor-set `source`
  (`scanner_guard`), not from the note: the note is only a label, and an admin
  who types the same "Automatic:" words gets an ordinary rule, not an automatic
  one (#3499). An automatic rule's row carries an **Automatic** badge, the
  explanation that it was added after repeated 404s, and a line that
  **requests these automatic rules refuse are logged but raise no security
  alert**.
- **A false positive heals itself** when the block expires. To lift it sooner,
  select **Remove** beside it, or use the lock-out commands below.
- A trip is claimed once per block window. If the guard decides not to block
  (the cap, a recent sign-in, a database error), it does **not** try again for
  that address until the window rolls over.
- At most **300** automatic rules per site are active at once (`max_auto_rules`
  in `config :kiln_cms, :scanner_blocking`; not an environment variable). Only
  rules the guard added count toward this cap — it is measured by the actor-set
  `source`, so an admin's own rule that happens to carry the "Automatic:" note
  no longer fills a slot (#3499). At the cap a new trip is skipped and a warning
  without any address is logged: the guard never removes a rule, because it is
  not allowed to.
- Counting is off the request path and **fails open**: if the counter is
  dropped under load or the database fails, the 404 renders and nothing is
  blocked. Counters live in the shared throttle table, so limits hold across
  nodes.
- Turning the setting off stops new blocks. Rules already created stay until
  they expire or you remove them.

### Watching it

The counter `kiln_cms.scanner_guard.blocked.count`, tagged `reason`
(`miss_threshold` or `bait_path`), counts new blocks; see
[Observability](observability.md#blocked-addresses). Each block is also one
`ip_auto_blocked` event in the security log. The address is never a metric tag
or a log field.

Neither creating the block nor the requests it then refuses raise an alert.
The refusals are written to the security log as `ip_block_refused` like any
rule's, with one more key, `source` `scanner_guard`, and are sampled apart
from the refusals by an admin's rules (20 client networks per site per window
for each, on each node), so a scanner flood cannot crowd out an alert about an
admin's rule. Which kind a rule is was recorded when it was created and
cannot be changed. Where an admin's rule and an automatic one both contain an
address, the admin's rule matches and alerts. Automatic rules created before
the upgrade to v1.14.0, or by a node still on an earlier release
during a rolling deploy, count as an admin's and keep alerting until they
expire (see
[Running more than one server](security-alerts.md#running-more-than-one-server)).

### What can go wrong

| You see | Meaning |
|---|---|
| Nothing is ever blocked | The variable is not set, or is set to a value Kiln did not recognize (a warning on stderr names it). Or the site is behind a proxy with no `TRUSTED_PROXIES`, or your test client is on a private network. |
| **Automatic blocking skips some requests.** on `/editor/ip-blocks` | Kiln can't tell whether forwarding headers come from a proxy, so it doesn't count requests that carry one. Do what the notice says and restart: on Fly.io, Railway or DigitalOcean App Platform set `CLIENT_IP_HEADER`, behind your own proxies list them in `TRUSTED_PROXIES`, and only with nothing in front set that to `none` ([With no proxy in front](#with-no-proxy-in-front)). |
| Every visitor gets an empty `403` after you set `TRUSTED_PROXIES=none` | There is a proxy, load balancer or CDN in front after all, and its address was blocked. List its addresses in `TRUSTED_PROXIES`, restart, and [lift the block](#recovering-from-a-lock-out). |
| A visitor reports an empty `403` | Their address tripped the limit (a crawler gone wrong, a link checker, a browser extension, a shared address, or a page elsewhere that makes browsers request missing paths; see [How a visitor can end up blocked](#how-a-visitor-can-end-up-blocked)). Find the rule on `/editor/ip-blocks` by its note and **Remove** it, or wait for the expiry. Consider raising `KILN_SCANNER_BLOCKING_THRESHOLD`. |
| A search engine's address is blocked (most often Baiduspider or YandexBot) | Its claim was proven false, or its reverse zone gave no answer while this node's resolver answered others (#2588), or answered too slowly to leave time for the forward query (#2840), so its misses counted. Check the address against [Verified search engines](bot-budgets.md#verified-search-engines); if it is the engine's, **Remove** the rule or wait for the expiry. |
| A YandexBot, Baiduspider or SeznamBot address is blocked during that engine's DNS outage | Its PTR name is not one of the engine's documented crawl hosts, and the name's forward query got no answer, so its misses counted (#3451). The same happens when it is this node's own forward (A and AAAA) lookups that fail while its reverse ones are answered (#2840); check them as in [Check that a node can verify crawlers](bot-budgets.md#check-that-a-node-can-verify-crawlers). Over IPv6 the first such lookup also marks the `/64`, so unproven claims from its other addresses count too. Once the engine's zone answers again, check the address as in [Verified search engines](bot-budgets.md#verified-search-engines); if it is the engine's, **Remove** the rule or wait for the expiry. Kiln retries a lookup that got no answer after 5 minutes; the one that verifies the address exempts it and clears the mark, unless an address in the `/64` was proven false. If the engine has renamed its crawl hosts, report it: the list is in Kiln's code, not a setting. |
| A DuckDuckBot IPv4 address is blocked | One of three things: it was still outside DuckDuckGo's published list in a fetch made at least a day after its first miss here (#2852); this node had no list that could answer (never fetched, stale, turned off with `KILN_CRAWLER_RANGES=false`, or holding no IPv4 range) and the address sent more than twice the threshold of DuckDuckBot misses in one window, fewer if it also sent other misses (#3503); or it asked for bait paths. Check the address against [duckduckbot.json](https://duckduckgo.com/duckduckbot.json), and what the node holds with `Ranges.status()` ([step 5](bot-budgets.md#check-that-a-node-can-verify-crawlers)). If DuckDuckGo's list names the address, it is verified once a node has fetched that list; **Remove** the rule or wait for the expiry. If it does not, the claim is most likely spoofed. |
| A DuckDuckBot IPv6 range is blocked | The `/64` sent more than twice the threshold of DuckDuckBot misses in one window (fewer if it also sent other misses), or another address in it recently failed a lookup (#3450, #2838). DuckDuckGo publishes no IPv6 crawler addresses, so nothing can verify the claim. **Remove** the rule or wait for the expiry if you know the range. |
| A log error `Crawler sighting store unavailable (…)` | The database did not answer the 404 guard's question about when it first saw a DuckDuckBot address outside the list: an outage, or the `crawler_sightings` table missing because the migration has not run. Logged at most once a minute per server. Until it answers, such claims are not counted except where a server already holds the sighting. Run the migrations (`mix ash.migrate`; in a release, `bin/migrate`) or restore the database. The metric `kiln_cms_crawler_verification_sighting_unavailable_count` counts each unanswered question. |
| An IPv6 crawler's new addresses are counted | Another address in the same `/64` failed its lookup in the last hour, or got no answer to its reverse query while this node's resolver worked (#2838), or got no answer to the forward query for a name that is not a documented crawl host (#3451) or after a reverse answer too slow to leave it time. The crawler's verified addresses stay exempt; only its requests from addresses DNS has not verified yet count. On a `/64` shared with others (a hosting provider's), that may be another customer's doing. If the blocked range is the engine's, **Remove** the rule or wait for the expiry; the mark itself expires an hour after the last failed or unanswered lookup in the `/64`. |
| An address you expected is not blocked | It is exempt (see above), the trip was skipped (cap, recent sign-in) and the window has not rolled over, or the count straddled two windows. |
| A warning `ScannerGuard: block skipped, at the automatic rule cap` | 300 automatic rules are active on the site. Wait for expiry, remove rules, or raise `max_auto_rules`. |
| A warning `ScannerGuard: block skipped, could not store the rule` | The rule could not be saved (a database fault, or the range was refused). The request was served normally. |

## How fast a change takes effect

Each node keeps a site's rules in a small cache for **one minute**. Adding or
removing a rule (in the console, by the scanner guard, or with
`KilnCMS.Release.remove_ip_blocks`) clears that cache on every node once the
save commits. An expiry takes effect at the second it passes, not at the next
refresh. A rule changed directly in the database is seen when the minute is up.

A request that read the rules just before the save is answered from what it
read, once, and its copy is not stored, so the next request on that node reads
the new rules (#2972). Before, that copy could land in the cache just after it
was cleared and keep the old rules in force for the rest of the minute. A node
that misses the cluster message still waits out the minute.

There is no environment variable for this: the behavior is fixed. (Automatic
blocking, above, has its own variables.)

## Recovering from a lock-out

If an admin blocked the range they work from (a shared proxy or a whole office
included), the console cannot be reached from it. An operator with shell access
to the running release lifts the block, from any network. Use `rpc`, not `eval`:
the change must reach the running node and clear every node's cache.

List the site's rules first (nothing is changed):

```sh
bin/kiln_cms rpc 'KilnCMS.Release.ip_blocks()'
```

Remove one rule, or every rule:

```sh
bin/kiln_cms rpc 'KilnCMS.Release.ip_blocks(cidr: "203.0.113.0/24", remove: true)'
bin/kiln_cms rpc 'KilnCMS.Release.ip_blocks(remove: true)'
```

Options: `org: "<slug>"` for a site other than the default one, `cidr:` to act on
one rule (typed any way the form accepts), `remove: true` to delete (without it
the call only lists). The result prints what was found or removed, and the
change takes effect on every node at once. It runs as the `:operator` system
actor, which may list and remove rules but not add them.

`rpc` exits `0` whatever the call returns, including an error such as an unknown
site slug or a `cidr:` with no rule. A script that must fail on an error matches
the result: `'{:ok, _} = KilnCMS.Release.ip_blocks(remove: true)'`.

Without a release, from a checkout or a database console, deleting the row also
works, and is seen when the one-minute cache runs out:

```sql
DELETE FROM ip_block_rules WHERE cidr = '203.0.113.0/24';
-- or, to clear every rule: DELETE FROM ip_block_rules;
```

You can also reach the console from another network, or over loopback, which is
never blocked.

## Things to know

- **Expired rules are not swept, but they do not hold the range.** An expired rule
  stops matching and stays on the page, marked **Expired**, until you **Remove** it
  or add the same range again: the new rule replaces the expired one. Adding a
  range that has an *active* rule still says "is already blocked".
- **It fails open.** If the rule list cannot be read (database down), requests are
  let through and a warning without any address is logged. Nothing is cached from
  a failed read, so the next request tries again.
- **No address is logged.** Every refusal counts on the
  `kiln_cms.ip_block.refused.count` counter, tagged by surface and by the
  matched rule's `source` (`admin` or `scanner_guard`, #3499; see
  [Observability](observability.md#blocked-addresses)), and a sample of them is
  written to the security log as `ip_block_refused` with the rule, surface and
  source only. Neither carries the address, nor does the `blocked_ip` alert
  ([ADR 0026](decisions/0026-the-ip-block-list-fails-open-and-covers-dynamic-routes-only.md),
  amended for the security event).
- **Automatic rules share the list.** They carry an expiry, so they follow the
  "expired rules" behavior above too, and the scanner guard may only add rules;
  an admin can still remove one at any time. Their refusals raise no
  `blocked_ip` alert (see [Watching it](#watching-it)). An admin cannot add a
  rule for exactly the range of an active automatic one ("is already
  blocked"): remove the automatic rule first. A wider admin range that
  contains it can be added, and is the rule that matches.
- **Not in the API.** Block rules are not on JSON:API, GraphQL or MCP, so an API
  key can neither read nor edit them. Only an organization admin, in the console.
- **Upgrading** adds a table, `ip_block_rules`; nothing existing changes. Rolling
  back leaves the table in place and unused. A second, additive
  migration (#2810) adds `ip_block_rules.source` (`admin` by default, not
  backfilled), which records whether the scanner guard added a rule; a
  release without it ignores the column.

To do the opposite, and admit only listed networks to the console and sign-in,
see [Restricting sign-in to your networks](admin-allowlist.md). A block always
wins: an address that is both blocked and allowlisted is blocked.

To slow a client down rather than refuse it, by what its user agent says it is
(a crawler, a script, no user agent), see [Bot budgets](bot-budgets.md).

See also the [threat model](threat-model.md#blocked-addresses) and the
[policy matrix](policy-matrix.md).
