# 0113. Browser Fetch Metadata sizes a 404 allowance and never exempts a request from the scanner guard

- **Status** — accepted (2026-12-16). Amends the false-positive guards of the
  smart 404 guard (#2253): a request carrying browser Fetch Metadata is no
  longer among the requests that never count. Extends the claim tally of
  [ADR 0095](0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md)
  into one allowance per client, shared with browser-signed misses.
- **References** — [#2253](https://github.com/The-Verscienta/kiln_cms/issues/2253)
  (smart 404 blocking, which added the Fetch Metadata exemption);
  [#3450](https://github.com/The-Verscienta/kiln_cms/issues/3450) and
  [#3503](https://github.com/The-Verscienta/kiln_cms/issues/3503) (the claim
  tally this reuses); [ADR 0095](0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md).
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Changed ([long form](../changelog/unreleased.md#scanner-guard-browser-misses))
  and Upgrade notes
  ([long form](../changelog/unreleased.md#scanner-guard-browser-misses-upgrade)).

## The problem

With `KILN_SCANNER_BLOCKING` on, `KilnCMS.Security.ScannerGuard` blocks an
address that sends too many delivery 404s, or a few on bait paths such as
`/wp-login.php`. Since #2253 it left out, entirely, any request carrying
`Sec-Fetch-Mode` or `Sec-Fetch-Dest`, or a `Sec-Fetch-Site` other than `none`
or `same-origin`. The reason was sound: a page elsewhere can make its
visitors' browsers request missing paths on a site, and those visitors should
not be blocked for it. A person following a stale link sends the same headers.

But the headers are a client claim. Any client can send them, with any value,
and Kiln cannot tell a browser sent there by another page from anything else
that sends them: the requests are identical. The exemption covered the bait
counter as well as the miss counter, so it had no bound, and the moduledoc's
"bait paths count for everyone" was not true of these requests. No rule about
the headers' presence or values can both protect those browsers completely
and count every other client that sends them.

## Decision

**Fetch Metadata never decides whether a miss counts. It sizes a bounded
allowance for ordinary misses, and it is recorded on the block event as a
hint.**

- **Bait hits count whatever headers they carry**, with one exception: a bait
  hit whose `Sec-Fetch-Site` is `cross-site` or `same-site` (another site's
  page asked for it) is charged as an ordinary browser-signed miss, below,
  not to the bait counter. A bait path costs a page elsewhere nothing to
  name, so charging such hits to the five-hit bait counter would let any page
  get its visitors blocked within a handful of requests.
- **An ordinary browser-signed miss**, from a request whose user agent names
  no search engine, is charged first to the client's allowance: `threshold`
  per `window_ms`, the same client key as the miss counter (an IPv4 address,
  an IPv6 `/64`). Past it, the miss also charges the miss counter, so a client
  sending only these trips on miss `2 × threshold + 1` of a window (121 with
  the defaults). No new setting.
- **One allowance per client.** The bucket is the existing claim tally,
  `scanner_404_claim`: unverifiable crawler claims (ADR 0095) and
  browser-signed misses draw on it alike, so a client that sends both kinds
  gets one allowance, not two.
- **A search-engine claim keeps its own rules.** A verified claim stays
  exempt from the miss threshold; a claim proven false counts from its first
  miss and gets no allowance for its headers; with
  `KILN_CRAWLER_VERIFICATION=false` the engine's name is still enough.
- **`ip_auto_blocked` gains `fetch_metadata: true`** when the tripping request
  was browser-signed, so an admin can tell a likely page-driven block from a
  plain scanner in the security log. It is a client claim, not proof.
- **`/wp-includes` leaves the default `bait_paths`.** Imported WordPress
  content loads scripts and images from it as same-origin subresources, and
  those 404s are hidden from the **404s** tab
  (`KilnCMSWeb.MissedPathTracking` leaves out `/wp-includes`), so a migrated
  site could not see what was blocking its visitors. Such misses are now
  ordinary ones. A list an overlay sets replaces the default and is kept as
  written.

## The accepted residual

A page elsewhere can again get its visitors' addresses blocked: it now takes
`2 × threshold + 1` missing-path requests from one address in a window, where
before it could not happen at all. The allowance absorbs accidental volume
(stale links, broken images); it gives no protection against a page built for
the purpose. What follows from that, also stated in the
[threat model](../threat-model.md#scanner-404-blocking-2253):

- a block lasts `KILN_SCANNER_BLOCKING_BLOCK_MINUTES` (60 by default, up to
  7 days);
- a shared public address (carrier NAT, an office or campus gateway) is one
  client, and its users' misses add up;
- a page with enough distinct visitors can fill `max_auto_rules` (300 per
  site), after which new automatic blocks, scanners' included, are skipped
  until rules expire or are removed;
- signed-in staff are not exempted from automatic blocks: a blocked address
  is refused the console too. A successful sign-in from the address in the
  last 24 hours prevents the block, and blocks expire.

The guard stays opt-in, and private, CGNAT and trusted-proxy addresses are
still never counted.

## Rejected

- **Bait counts regardless, browser-signed ordinary misses stay fully
  exempt.** Closes the bait counter but leaves unlimited ordinary misses for
  any client that sends the headers, which is the guard's other half:
  guessing a thousand slugs is what the miss threshold is for. And it buys
  little protection for visitors, since a page set on getting them blocked
  would name bait paths, which count. The only traffic it protects is
  accidental, and a bounded allowance covers that.
- **Doing nothing.** Keeps visitors fully protected, but the guard then does
  not count any client that sends the headers, which is not what its
  documentation told operators who turned it on.
- **Checking the header values** (`Sec-Fetch-Dest: document`, a known
  `Sec-Fetch-Mode`). The values are as freely chosen as the headers.
- **Referer, `Sec-CH-UA` or the user agent as evidence of a browser.** Equally
  client-chosen.
- **A separate allowance bucket for browser-signed misses.** Two buckets give
  a client that sends both kinds two allowances; one bucket keeps the bound at
  `2 × threshold + 1`.
- **A larger bait threshold for browser-signed requests.** A page elsewhere
  can send as many requests as it likes, so any fixed number is the same
  trade as the allowance, on the counter that is meant to be strict.

## Follow-up

**Exempting signed-in staff from automatic blocks** was considered and not
built here: let a request that `KilnCMSWeb.Plugs.IpBlock` would refuse through
when the matched rule's `source` is `scanner_guard` and the session holds a
valid signed-in user with an editorial tier on the site (and the same in
`KilnCMSWeb.IpBlock` for the sockets), while an admin's own rules keep
refusing everyone. It needs the session loaded and verified for blocked
requests only, which the plug does not do today, and its own tests for forged
and expired sessions. Until then, the recent-sign-in check, the expiry and the
lock-out commands (`KilnCMS.Release.ip_blocks/1`) are the mitigation.
