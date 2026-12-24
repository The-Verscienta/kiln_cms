# 0054. In crawler verification, a silence the claimant controls counts against it, and one the vendor controls does not

- **Status** — accepted (2026-11-13), recording the rule #2837 shipped for
  #2588. It decides how the smart 404 guard reads a DNS lookup that got no
  answer; what the rate limiter charges for one is unchanged. Partly
  superseded by
  [ADR 0086](0086-an-ipv6-64-that-produced-claimant-controlled-negative-evidence-loses-the-404-exemption-for-unproven-claims.md)
  (#2838): a pending, skipped or unverifiable claim no longer keeps the
  exemption when it comes from an IPv6 `/64` where another address recently
  failed its lookup or went silent while the resolver answered, and a PTR
  silence while the resolver fails no longer keeps it in a `/64` where
  another address failed. Amended 2026-11-30 by
  [#3451](https://github.com/The-Verscienta/kiln_cms/issues/3451): an
  unanswered forward query keeps the exemption only for one of the engine's
  documented crawl hosts (see "Amendment (2026-11-30, #3451)"). Amended
  2026-12-23 by [#2840](https://github.com/The-Verscienta/kiln_cms/issues/2840):
  an answered PTR query is an answer for the resolver-health signal, whatever
  the forward query did (see "Amendment (2026-12-23, #2840)"). Amended
  2026-12-24 by [#4013](https://github.com/The-Verscienta/kiln_cms/issues/4013):
  the resolver's time ends 100 ms before the lookup's deadline, so a lookup
  that runs out of time always ends the same way (see "Amendment (2026-12-24,
  #4013)"). An
  unverifiable claim no longer keeps it without limit either
  ([ADR 0095](0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md),
  #3450, #3503).
- **References** — [#2588](https://github.com/The-Verscienta/kiln_cms/issues/2588)
  and [#2837](https://github.com/The-Verscienta/kiln_cms/pull/2837), which
  built it; [#2841](https://github.com/The-Verscienta/kiln_cms/issues/2841),
  which asked for this record; #2254 and
  [#2591](https://github.com/The-Verscienta/kiln_cms/pull/2591) for the
  verifier itself; the questions this record left open,
  [#2840](https://github.com/The-Verscienta/kiln_cms/issues/2840) and
  [#2838](https://github.com/The-Verscienta/kiln_cms/issues/2838) (see "Not
  decided here");
  [ADR 0055](0055-a-fresh-published-list-proves-a-duckduckbot-claim-false-on-its-own-and-a-stale-one-decides-nothing.md)
  for the claims a published list decides instead.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md) (quoted from its long form in `docs/changelog/v1.13.0.md`):
  "Crawler verification holds up better against lookup starvation, cache
  churn and silent reverse zones" (Security), and its upgrade note on the
  404 guard.

## The problem

With `KILN_SCANNER_BLOCKING` on, `KilnCMS.Security.ScannerGuard` blocks an
address that racks up 404s, but a client whose user agent names a search
engine skips the miss threshold until `KilnCMS.CrawlerVerification` proves the
claim false. A real crawler's misses must not get its address blocked; a
scanner that types "Googlebot" must not get the same pass.

The DNS check asks two zones. The PTR query goes to the reverse zone of the
client's address, which whoever holds the address controls. The forward
query, for a name the PTR record gave, goes to the engine's own zone
(`googlebot.com`, `search.msn.com`), which only the engine controls. Either
can go unanswered: a timeout, a SERVFAIL, a refused query.

Until #2837 every unanswered lookup kept the exemption, because a DNS error
is not proof of a lie. That let a scanner on a network whose reverse zone it
leaves silent (a tunnel broker's IPv6 space, say) claim to be Googlebot and
never be counted. Counting every silence instead would count real crawlers
whenever DNS itself is down. So the question was whose silence it is, and how
a node tells "this address's zone is silent" from "my resolver is broken".

## Decision

**A silence counts against the claim when the claimant could have caused it,
and never when only the engine could have.** In
`ScannerGuard`'s `exempt_claim?` clauses:

- **A PTR query with no answer counts, while the resolver is healthy.**
  `CrawlerVerification.check/3` answers `{:unverified, :error}`, and the claim
  keeps the exemption only while `CrawlerVerification.resolver_failing?/1` is
  true. Otherwise the silence is the address's own reverse zone, and its
  misses count like anyone's.
- **A forward query with no answer, for a name under the claimed engine's
  domain, keeps the exemption,** whatever the resolver's health. `check/3`
  answers `{:unverified, :forward_error}`. Only Google can make a
  `googlebot.com` name go silent, so a scanner cannot buy the exemption this
  way: it would need a PTR record naming a host under the engine's domain,
  then a silence it does not control.
- **The forward query must have had its full budget.** It is
  `:forward_error` only when it was given at least `:query_timeout_ms`
  (1 second) before the lookup's 3-second deadline. A PTR answer slow enough
  to starve it is the client's zone at work, so that reads as plain `:error`.
  So does a cached result written before the budget was recorded: an unknown
  budget counts toward the client, never toward the exemption.
- **A proven failure counts, and everything else keeps the exemption,** as
  before: verified, pending, skipped, unverifiable and not-public claims.

**"The resolver is failing" is decided by a canary, a PTR query for a fixed
third-party address.** `resolver_failing?/1` is false while some lookup on
this node got an answer within `:health_window_ms` (1 minute). Otherwise it
starts at most one canary per window: the same bounded lookup a claim gets,
for `:canary_address` (`8.8.8.8` by default, configurable), never a visitor's
address. The canary runs on a one-slot supervisor of its own, so it runs
even when every lookup slot is busy, and it charges no rate cap and caches
nothing. An unanswered canary marks the resolver failing; an answered one
marks it healthy and counts as a fresh answer.

As #2837 put it, an attacker can't make a fixed, well-run reverse zone go
silent, so they can't fake "resolver down" with their own silent lookups. A
counter of consecutive errors could be driven by those lookups, which is why
the canary decides instead.

**Until a canary has found otherwise, the resolver is healthy.** While the
window's canary runs, or when it cannot start, the last verdict holds, and
that verdict starts as healthy: misses count. A scanner who sets off the
check gets no free window while the canary is out. While the verifier's own
processes are restarting, `resolver_failing?/1` also answers false.

**The canary is off unless the 404 guard is on.** `ScannerGuard` is the only
caller of `resolver_failing?/1`, and it asks only for an `:error` claim, so
a default install (`KILN_SCANNER_BLOCKING` unset) never sends one.

**A node that cannot reach the canary keeps the exemption.** If a node's
resolver cannot reach `8.8.8.8`'s reverse zone, while also getting no
answers for claims, the canary reads failing, and PTR silences keep the
exemption, as before #2837. A node with no DNS egress at all behaves this
way. Here the guard fails toward exempting, which is toward not blocking.

## Rejected

- **Every silence keeps the exemption (the 1.9.0 rule).** A scanner chooses
  its own reverse zone's behavior, so it could choose silence and never be
  counted.
- **Every silence counts.** A forward silence is in the engine's zone, so a
  DNS problem at Google or Bing would get real crawlers blocked. A PTR
  silence during a resolver outage would do the same to every crawler at
  once.
- **A count of consecutive errors as the health signal.** The node already
  keeps one, for its "20 DNS lookups in a row" warning. As a decision it can
  be driven by the attacker's own silent lookups: enough of them in a row
  would read as "resolver down" and restore the exemption for everyone.
- **A canary chosen from the traffic,** such as the last address that
  answered. The attacker shapes the traffic. A fixed address in a zone run by
  a large operator is outside their reach; the address is configurable for a
  node whose resolver cannot see `8.8.8.8`.
- **Counting a forward silence however little time it had.** A client's
  reverse zone can answer just before the deadline and leave the forward
  query no time, turning its own delay into the engine's silence.

## Consequences

- With the 404 guard on, a real crawler whose reverse zone is slow or flaky
  (Baidu's and Yandex's are the likeliest) is counted like a silent one while
  the resolver answers other lookups, and its address can be blocked. The
  block expires, and an admin can remove it.
- A partial recursion outage can look healthy: an answer the resolver serves
  from its cache (the canary's included) marks it working for a minute while
  the queries it must recurse for fail. Real crawlers' misses are counted
  meanwhile. Both cases are residuals in the
  [threat model](../threat-model.md#scanner-404-blocking-2253).
- The rate limiter is unaffected: `:error` and `:forward_error` are both "not
  proven", held to the browser ceiling.

## Not decided here

- **Whether a PTR answer whose forward query errored is an answer.** For the
  resolver-health signal, a lookup whose PTR query answered but whose forward
  query got no answer counts as unanswered today: it does not refresh the
  last-answer time `resolver_failing?/1` reads, and it advances the
  consecutive-errors warning, though the resolver did answer.
  [#2840](https://github.com/The-Verscienta/kiln_cms/issues/2840), question 1,
  decides it. *Decided 2026-12-23: it is an answer. See the amendment below.*
- **Rotation inside one IPv6 `/64`.** The guard counts IPv6 per `/64`, but a
  claim is checked per address, and pending and skipped claims keep the
  exemption. A scanner sending each request from a fresh address in its `/64`
  is always judged before its lookup has finished, or with none started, so
  the silence rule above never reaches it.
  [#2838](https://github.com/The-Verscienta/kiln_cms/issues/2838) decides it.

## Amendment (2026-11-30, #3451): the forward-error exemption needs a documented crawl host

The decision took any name under the claimed engine's domain to be one only
the engine can silence. That holds for `googlebot.com`, `search.msn.com` and
`applebot.apple.com`, which name crawlers. It does not hold for `yandex.ru`,
`yandex.net`, `yandex.com`, `baidu.com`, `baidu.jp` or `seznam.cz`, which
hold far more: someone delegated a name there can leave it lame, point a PTR
record at it, and so cause the silence. The owner chose to narrow the
exemption, and nothing else (#3451, 2026-11-29).

- **A forward query with no answer, given its full budget, keeps the
  exemption only when the silent name is one of the engine's documented crawl
  hosts:** names under `spider.yandex.com`; names under `crawl.baidu.com` or
  `crawl.baidu.jp`; and `fulltextrobot-<label>.seznam.cz`, one label
  (`KilnCMS.CrawlerVerification.Engines.crawl_host?/2`). Google, Bing, Apple
  and Mojeek have no narrower entry, so any name under their verification
  domain counts as one. When several names went unanswered, one budgeted
  crawl host is enough. It still holds whatever the resolver's health or the
  `/64`'s mark. `crawl.baidu.jp` is not in the decision's list. It was added
  because `baidu.jp` is a verification domain and Baidu's crawlers have names
  under `crawl.baidu.jp`.
- **For any other name, the claim is read as `:error`:** exempt only while
  the resolver is failing and the `/64` is not marked, and it marks the `/64`
  as [ADR 0086](0086-an-ipv6-64-that-produced-claimant-controlled-negative-evidence-loses-the-404-exemption-for-unproven-claims.md)'s
  amendment says.
- **Verification and the rate limiter are unchanged.** `check/3` still
  answers `{:unverified, :forward_error}` for any host under the broad
  domains, and a name there that resolves back to the address still verifies
  it. The guard then asks `CrawlerVerification.crawl_host_silence/3`, which
  reads only this node's cache.
- **A cache that cannot answer is not a verdict.** `crawl_host_silence/3`
  answers `:unknown`, and the guard reads that like `:skipped`, the answer
  `check/3` gives in the same state: exempt unless the `/64` is marked. An
  address with no cached result is `:not_silent`.
- **No new kind of DNS query.** The crawl-host check reads names the lookup
  already has. The resolver canary above, unchanged and still at most one
  query a window, now also runs when the guard or a network mark asks about
  one of these other names. So `resolver_failing?/1` is no longer asked only
  by `ScannerGuard`, and no longer only for an `:error` claim. The
  verifier also asks it before it writes or reads a `:silent` mark
  (ADR 0086). It is still never asked with the 404 guard off.

**Rejected:** tallying repeated forward errors behind a new mark and a dated
check of the vendor's own zone (option 2). It needs a new outbound query for
each domain. The owner would revisit it if lame-delegation scanners are seen.
Narrowing the verification domains themselves was rejected too: a vendor
that renamed its crawl hosts would then have its real crawlers proven false.

**What is left.** A lame delegation under a documented crawl host still buys
the exemption, and so does one anywhere under `mojeek.com`
([#3478](https://github.com/The-Verscienta/kiln_cms/issues/3478) tracks
Mojeek's IP list). A vendor that renames its crawl hosts loses the exemption,
but not verification, until the table is updated. So while that vendor's zone
does not answer, and this node's resolver does, its real crawlers' misses
count. A real crawler whose name is already outside the table is in the same
position.

## Amendment (2026-12-23, #2840): an answered PTR query is an answer

This settles the first question under "Not decided here". The owner decided
(#2840, 2026-12-18) that a lookup whose PTR query was answered and whose
forward query then got no answer counts as healthy. The health signal asks
whether this node's resolver answers, and it did. The silence that followed
is in the zone the name belongs to, whoever controls it.

- **The rule.** Any answer to the PTR query, "no such record" included,
  refreshes the last-answer time `resolver_failing?/1` reads. It does not
  matter whether the forward queries were confirmed, contradicted or never
  answered, or whether they had their full budget. A PTR query that errors is
  still no answer.
- **One rule for both signals.** The consecutive-errors warning ("20 DNS
  lookups in a row") uses the same test, so such a lookup resets its count.
  The canary does too: it asks only whether `:canary_address`'s PTR query was
  answered.
- **A lookup killed at its deadline is still unanswered,** even when its PTR
  query had been answered and only the forward query was running. The kill
  leaves nothing but a timeout to read. When the time runs out this is close
  to chance: the resolver's own timeout and the kill fall within about a
  millisecond of each other, and a resolver that returns first is read as
  answered. Both outcomes were "unanswered" before; now they differ. *No
  longer chance since 2026-12-24: see the amendment below.*
- **What the claim itself is read as does not change.** `check/3` still
  answers `:forward_error` or `:error` as decided above.

**The costs.**

- A node whose PTR queries work and whose forward queries all fail no longer
  logs the warning, although it verifies no crawler by DNS. (If the forward
  queries run its lookups into the deadline, some are killed and still count
  toward it.) The `:lookup` telemetry event still shows the failure: every
  such lookup for a name under the claimed engine's domain has `result`
  `:timeout` or `:error`.
- On such a node the resolver reads as healthy, so PTR silences count, and so
  do forward silences for a name that is not a documented crawl host. The
  "partial recursion outage" consequence above now covers this case.
- A forward query starved by a slow PTR answer reads as `:error` for every
  engine, Google, Bing and Apple included. Such a claim used to stay exempt
  once the canary had failed; now its own PTR answer makes the resolver read
  as healthy, so its misses count for at least the health window. An
  overloaded resolver produces this for real crawlers.
- A lookup vouches for the resolver when its own `/64` is marked. See
  [ADR 0086](0086-an-ipv6-64-that-produced-claimant-controlled-negative-evidence-loses-the-404-exemption-for-unproven-claims.md)'s
  amendment of the same date.

A claimant gains nothing by it. Whoever controls a reverse zone could already
refresh the signal with any answered PTR query, and a healthy reading makes
the guard count more, not less.

**Rejected:** keeping the warning on the old rule while the health signal
takes the new one. One node would then log that DNS is failing while the
guard treats its resolver as working.

## Amendment (2026-12-24, #4013): the resolver's time ends before the kill

The previous amendment left one outcome close to chance: a lookup whose
forward query used all the time left ended either as the resolver's own
timeout (answered) or as the kill (unanswered), about a millisecond apart.

- **The rule.** The resolver's time ends 100 ms before the lookup's deadline:
  2.9 of the 3 seconds. The margin is fixed, not a setting; a deadline under
  200 ms gives up half of itself instead. The kill stays, for a resolver that
  does not return in the time it was given.
- **The outcome.** A lookup that runs out of time ends as the resolver's
  timeout, and what that means depends only on the PTR query:
  - *The PTR query was answered and a forward query ran out:* **answered**.
    It refreshes the last-answer time and resets the consecutive-errors
    count. The claim reads as `:forward_error` if the forward query had its
    full budget and `:error` if it did not, as decided above.
  - *The PTR query itself ran out:* **unanswered**, and `:error`. No PTR
    answer came, so nothing vouches for the resolver.
- **A full budget is measured to the end of the resolver's time,** not to the
  deadline, because that is the time the forward query really gets. The PTR
  answer must now arrive within 1.9 seconds, not 2, for a forward silence to
  be the engine's.
- **A killed lookup is still unanswered,** but it now means a resolver that
  overran its time, not a slow zone.

**The costs.** A lookup has 100 ms less for DNS. And where PTR queries are
answered and every forward query fails, no lookup is killed any more, so the
warning is never logged there; the `:lookup` telemetry event still shows the
failure. The previous amendment's other costs, which held for some of the
lookups that ran out of time, now hold for all of them.

**Rejected:** reading a killed lookup as answered when its PTR query had been.
The kill would have to recover what the dead process knew, and a resolver that
overruns its time is not evidence of one that works.
