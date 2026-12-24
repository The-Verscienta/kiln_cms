# 0020. Human verification is deployment-wide, and fails open only within the sign-in budget

- **Status** — accepted (2026-11-08). Partly superseded by
  [ADR 0022](0022-a-challenge-provider-is-a-plugin-contract-and-the-core-enforces-its-claims.md):
  the provider is now a plugin contract, and reCAPTCHA v2 is built in.
  Amended 2026-11-28 by
  [#2499](https://github.com/The-Verscienta/kiln_cms/issues/2499) (a
  tokenless attempt may probe the provider when no outage has been seen), and
  2026-11-30 by
  [#3545](https://github.com/The-Verscienta/kiln_cms/pull/3545)
  (a check this node could not run is not an outage, see "Amendment
  (2026-11-30)"), and 2026-12-17 for 1.17.0 (the `api_sign_in` default is
  deprecated, and the API sign-in counts per client range; see "Amendment
  (1.17.0)"), and 2026-12-23 by
  [#2505](https://github.com/The-Verscienta/kiln_cms/issues/2505) (a site may
  set its own provider and keys for its public forms, never for sign-in; see
  "Amendment (2026-12-23)").
- **References** — [#2249](https://github.com/The-Verscienta/kiln_cms/issues/2249)
  (the first of three parts), following
  [ADR 0018](0018-a-site-may-only-lower-a-deployment-ceiling-refused-on-write-clamped-on-read.md)
  and #478 (`KilnCMS.Accounts.AccountThrottle`).
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md).

## The problem

#2249 asks for a CAPTCHA on password sign-in and registration. The
`AccountThrottle` budget (20 attempts per address per 15 minutes) already
bounds guessing against one account, but it is a lockout: an attacker who
spends it locks the owner out for the window. A challenge is the softer step
before that, for the attempts that look like a run. Four questions decide
whether it helps or becomes a new way to hurt people:

- **Who sets it.** Most of Kiln's sign-in settings are a site's (#2246, #2248).
  An account is not: one `User` signs in on every site it belongs to.
- **What a refusal costs.** If a refused attempt spends the account budget, an
  attacker who never solves a challenge still locks the owner out, and the
  challenge has become the lockout it was meant to soften.
- **What happens when the provider is down.** Failing closed hands a third
  party's outage the power to stop everyone signing in. Failing open hands an
  attacker a way past the control: make the provider look down.
- **What it tells an attacker.** A challenge asked for on known accounts and
  not on unknown ones is an account-existence oracle.

## Decision

- **Operator-only and deployment-wide.** The provider, its keys and the modes
  (`sign_in` `:off | :adaptive`, `registration` `:off | :adaptive | :always`)
  are the operator's (`KilnCMS.Challenge`, `CHALLENGE_*`). There is no per-site
  setting. By ADR 0018's test, a site's looser setting must cost only that
  site; a site that switched sign-in challenges off would be the door every
  other site's accounts are guessed through, because the account is the same.
  Whether a challenge is needed is decided from the account's and the caller's
  counters, never from the host that was dialled.
- **Enforced on the actions.** `ThrottleSignIn` (on `:sign_in_with_password`)
  and `RequireRegistrationChallenge` (on `:register_with_password`) call
  `KilnCMS.Challenge.Gate`, so the LiveView, the no-JavaScript form POST and
  the headless endpoint pass one check. The headless endpoint is opted in
  separately (`api_sign_in`, off by default), because turning it on changes a
  published contract for every app that signs people in.
- **Two axes, each with free attempts spent atomically.** The account axis is
  a bucket keyed on the *submitted* address, so an address with no account is
  asked exactly when one with an account would be. The client-address axis is
  reserved before the password is checked and refunded when it was right, so
  in effect it counts failures. Each spend is one increment-and-compare
  (`ThrottleStore.hit/5`), so a burst at the start of a window cannot all read
  "under the threshold" and skip the challenge together. A read-only
  `ThrottleStore.peek/3` serves the pages that decide whether to draw the
  widget before the first submit, and the fail-closed point; it never admits.
- **A refusal costs nothing.** The gate runs after the per-IP `:auth` charge
  and before `AccountThrottle.consume/1`. An attempt refused for want of a
  challenge never reaches the budget and pays no bcrypt. The budget stays the
  only thing that admits. No simulated hash is needed for timing: whether a
  challenge is required never depends on whether the account exists.
- **Fail rules.** A refusal the provider gave never passes. Only "could not be
  asked" (timeout, transport error, `5xx`, `429`, a malformed answer, an
  unreadable or rejected secret, a crash) may admit, and only within bounds:
  for sign-in, the account's own budget, which applies anyway, and a separate
  closed point of `ip_closed_after` failed sign-ins per client address (20 by
  default); for registration, the existing per-address `:register` rate
  limit. Any other 4xx from the provider is a refusal. *Amended
  (2026-11-30):* a check this node could not run, which includes a failed
  lookup of the provider's host, is no longer "could not be asked".
- **A missing token fails open only during an observed outage.** When the
  widget's script cannot load, a real visitor has nothing to submit. Refusing
  them while admitting an attacker who sends junk (which reaches the provider
  and comes back unavailable) would be backwards. So for `outage_window` (60
  s) after a node sees an unavailable answer, a missing token on that node
  gets the same bounded treatment. The memory is node-local and lapses on its
  own.
- **Hostnames come from the deployment, not the request.** A token is accepted
  when the provider reports a host this deployment serves (the canonical host,
  the console host, any site's host) or one the operator listed in
  `CHALLENGE_HOSTNAMES`. The request's own `Host` header, or a LiveView join
  URL, is the caller's to choose, so it never vouches for where a token was
  solved.
- **Turnstile only, and the provider behaviour stays internal.** Turnstile adds
  one origin, `https://challenges.cloudflare.com`, which serves nothing but the
  widget. reCAPTCHA needs `www.google.com` in `script-src`, an origin with
  JSONP endpoints that is a known way round a strict policy. The
  `KilnCMS.Challenge.Provider` behaviour is not in the plugin SDK: an SDK
  callback is a promise for all of 1.x, and this shape should be proven by a
  second provider first.
- **The page policy widens only while a challenge can be shown.** Only the
  `:browser_auth` pipeline, and only with a usable provider and a mode that is
  not `:off`; byte-identical otherwise.
- **Never on the accessible ways in.** Passkeys, magic links, password reset,
  the second factor, single sign-on and invitations are never challenged, and
  the fallback copy names only the ones the site offers.

## Considered and rejected

- **A per-site mode now.** The bypass described above. Per-site keys (each
  site its own widget and secret) do not have that problem and are planned;
  a per-site sign-in mode is not.
- **Charging the budget before deciding.** Turns every unsolved challenge into
  a unit of the owner's lockout.
- **Deciding by reading the counters (check, then act).** A burst all reads
  the same count; the free attempts are spent atomically instead.
- **Failing closed on any provider error.** A Cloudflare outage would stop all
  password sign-in on every deployment that turned this on.
- **Failing open without a bound.** Blocking or slowing the provider's endpoint
  from the attacker's side, or sending tokens that time out, would switch the
  control off.
- **Trusting the request's host for the hostname check.** A POST can name any
  host; a token solved on another page that uses the same site key would pass.
- **Challenging magic links, reset, passkeys, 2FA or SSO.** Each is either a
  proof the attacker does not hold or the accessible way out for someone who
  cannot complete a check.
- **reCAPTCHA v3 (score only).** No user-visible step, a score with no clear
  threshold, and the same `script-src` problem.
- **Caching a verified token or a "passed" session flag.** A token is good for
  one verification; a flag would be a replayable pass.

## Follow-ups

The work is split so each part ships on its own:

1. This part: password sign-in and registration, Turnstile, operator config.
2. Public forms: a forms mode, what a form without a token does, the delivery
   and embed page policies. Shipped as a per-form setting under an operator
   ceiling, with unverified submissions held for review: see
   [ADR 0021](0021-a-form-opts-in-to-human-verification-and-an-unverified-submission-is-held-not-refused.md).
3. reCAPTCHA v2 and a plugin SDK callback for providers: shipped, see
   [ADR 0022](0022-a-challenge-provider-is-a-plugin-contract-and-the-core-enforces-its-claims.md).
   Per-site keys and a settings page for forms (sign-in stays
   deployment-wide) shipped with
   [#2505](https://github.com/The-Verscienta/kiln_cms/issues/2505), see
   "Amendment (2026-12-23)". Still open: a
   self-hosted proof-of-work provider to
   [#2506](https://github.com/The-Verscienta/kiln_cms/issues/2506).

Also: a deployment-wide trigger on the overall sign-in failure rate, for
credential stuffing spread thinly across many accounts and addresses.

## Amendment (2026-11-28, #2499): a tokenless attempt may ask whether the provider is up

[#2499](https://github.com/The-Verscienta/kiln_cms/issues/2499), item 2. The
decision above lets a missing token fail open only during an *observed*
outage, and the only thing that observed one was a submitted token coming
back unavailable. In a total outage the widget's script fails with the
provider, nobody submits a token, nothing is observed, and every attempt that
needed a check is refused: the lockout the fail rules were written to avoid.

**Decision.** A required sign-in or registration with no token, on a node
whose window is not armed, may send one probe
(`KilnCMS.Challenge.probe_outage/1`): a siteverify request for the fixed token
`kiln-outage-probe`, carrying only the secret. An unavailable answer arms
`outage_window` exactly as a token's would, and that attempt is decided as
during any outage; a real answer leaves everything as it was.

- **On demand and synchronous.** The probe runs in the request that needs it,
  under the existing `deadline`, so the attempt that found the outage is the
  one let through. A periodic probe would spend a request every interval on
  every deployment with the feature on, healthy or not, to serve a rare case.
- **One unavailable answer arms it,** the same bar as a token. A second
  strike would delay arming without making it harder to provoke: whoever can
  make one probe look unavailable can make two.
- **Rate-limited and single-flight per node.** One compare-and-swap on an
  `:atomics` slot created at boot (`KilnCMS.Challenge.OutageProbe`) allows one
  probe per node per `outage_probe_interval` (30 s, never under twice the
  deadline, so probes never overlap). Every other request is answered at once;
  none waits on the probe in flight. No probe while the window is armed (so a
  healthy answer can never extend it), within the interval of a real answer to
  a sign-in or registration, or for a client address past `ip_closed_after`,
  which an outage refuses anyway.
- **Never for public forms.** A form already holds a tokenless submission for
  review (ADR 0021), so a probe would decide nothing. Answers to forms also do
  not hold the probe off, since anyone can post one.
- **Built-in providers only.** Kiln writes Turnstile's and reCAPTCHA's request
  itself and can fix its contents. A plugin's `verify/2` is never called for a
  token nobody sent; with a plugin's provider, a total outage still refuses
  tokenless attempts. An SDK callback for an opt-in probe is a follow-up.
- **Only provider-side failures arm it.** `:timeout`, `:transport`,
  `:http_status`, `:malformed_response` and `:not_configured` do; `:crashed`
  and `:busy` (this node's own task failing, or its task supervisor full) do
  not, because a caller can provoke them. *Amended (2026-11-30):* nor does any
  other result meaning this node could not run the probe.
- **Operator off switch.** `outage_probe: false` in code config restores the
  previous behavior. There is no environment variable.

**What it does not change.** The probe is the request an attacker already
gets by submitting a junk token, sent by Kiln instead. It arms only when that
junk token would itself be admitted fail-open at that moment, within the same
bounds (the account budget, `ip_closed_after`, the `:register` limit). One
residual is shared with the token path rather than added: saturating the
node's own outbound connection slots (`KilnCMS.SafeFetch`) can time a probe
out exactly as it times a token's check out. Bounding that wait under the
deadline on both paths is a follow-up. *Amended (2026-11-30):* done, see
"Amendment (2026-11-30)". A widget blocked only in the visitor's
browser, with the provider reachable from the server, is not helped: the
probe is healthy and the attempt is refused.

**Rejected.** A periodic probe (cost on every healthy deployment); a signal
from the browser that the script failed to load, for now (it is the
client's to send, so it cannot arm anything on its own; a client signal the
server confirms is a follow-up); reusing `KilnCMS.Challenge.verify/4` (it would send `remoteip` and the
action, count as a token check, and run a plugin's code); waiting on a probe
in flight; arming on Kiln's own task failures; a lazily created slot (two first
requests could each create one and both probe); a new environment variable.

## Amendment (2026-11-30): a check this node could not run is not an outage

[#3545](https://github.com/The-Verscienta/kiln_cms/pull/3545). The
decision above let an attempt through when the provider "could not be asked",
without asking whose fault that was. A check that this node could not run, or
could not look up an address for, was counted as the provider failing, and it
opened the window for attempts with no token. That says nothing about the
provider, so it is no reason to waive the check.

**Decision.** Such a check has a result of its own,
`{:error, {:overloaded, reason}}`, outside `:unavailable`. `reason` is `:busy`,
`:too_many_outbound_requests`, `:lookup_unavailable` or `:no_socket`.
`KilnCMS.Challenge`'s moduledoc defines each.

- **It is refused.** A required sign-in or registration is refused as
  `:unavailable`, with the decision `:overloaded`, whatever the client
  address's failure count. It never opens or extends the window and is never
  an answer from the provider. A form submission is held
  ([ADR 0021](0021-a-form-opts-in-to-human-verification-and-an-unverified-submission-is-held-not-refused.md)),
  as when the provider can't be asked.
- **A window that is already open treats it like no token.** If this node's
  window was open before the check began, the attempt gets the same bounded
  treatment as one with no token. Refusing it would treat a visitor who solved
  the check worse than one who sent nothing. `Gate` reads the window before the
  check, so nothing that happens during it can open the window for that
  attempt.
- **A failed lookup never counts as an outage.** That includes an address or a
  URL Kiln may not use. A lookup can't tell this node's DNS from the
  provider's, and how long it took doesn't settle it. The cost is that the
  provider's own DNS failing no longer fails open, and a server that can never
  look its provider up refuses every attempt that needs a check, unless its
  window is already open.
- **The wait for an outbound slot is bounded.** A check waits at most a third
  of its deadline, and never over 500 ms. That is counted from when the check
  starts and shared by its requests, so one that gets its slot still has time
  to use it. If it waited and was then stopped at its deadline, or crashed, the
  wait decides, even if it got its slot late: the provider didn't have that
  time. Lookups that worked but took longer than the same limit in total are
  treated the same way.
- **The events decide, not the error text.** The slot, lookup and socket events
  are counted where the core sends the request (`KilnCMS.SafeFetch`'s `:pool`
  option), whatever the provider makes of the error. A pass or a refusal
  stands. So does a provider failure once every request has its slot and its
  address and none was short of a socket. No plugin contract changed
  ([ADR 0022](0022-a-challenge-provider-is-a-plugin-contract-and-the-core-enforces-its-claims.md)).
- **An ordinary crash still counts as unavailable,** as decided above, unless
  the check had waited for a slot, had an unfinished, failed or slow lookup, or
  had a request with no socket. A check whose process exits as `:shutdown`,
  `{:shutdown, _}`, `:killed` or `:noproc` counts as stopped on this node
  (`:busy`, unless it had waited for a slot), whatever stopped it. A plugin's
  provider can exit that way too, so a real outage there can be refused.
- **A probe this node could not run arms nothing.** The attempt is refused for
  want of a token, and the probe stays used for the interval, so it isn't sent
  again by every attempt while the node is short.

**What it does not cover.** Other faults on this node can still count as the
provider failing. `KilnCMS.Challenge`'s moduledoc and the
[threat model](../threat-model.md#human-verification-2249) list the known ones.

**Rejected.** Counting every crash, or every timeout, as this node's (it would
refuse people during real outages); refusing even when the window is already
open (above); counting a lookup that fails quickly as an outage (how long a
lookup took doesn't show why it failed); matching the error's text (it misses
a check that is stopped, and other callers rely on that text); a separate stored outcome for a held form (it would change
the API and the console for a difference the verify event already shows).

## Amendment (1.17.0, 2026-12-17): the API sign-in's default is deprecated, and its account count is per client range

Recorded with
[ADR 0116](0116-a-browser-that-signed-in-to-an-account-before-is-known-to-that-account-only-and-installation-wide-pressure-asks-every-other-browser-sign-in-for-the-check.md),
which adds the known-device cookie and installation-wide pressure on the
browser sign-in.

**The `api_sign_in` default is deprecated, not flipped.** The decision above
kept `POST /api/auth/sign_in` opted out by default because turning it on
changes a published contract. That reason still holds for one more stretch,
so the default stays `false` in 1.17.0 and is announced to change under the
API's own deprecation process ([API guide](../api.md#human-verification)):
at least two minor releases and at least six months, whichever is longer.
The earliest release that may challenge the endpoint by default, wherever a
usable provider is configured, is the next major, **2.0.0**, since an unset
value changes meaning ([overlay contract](../overlay-contract.md)), and not
before **2027-06-17**. Until then:

- `KilnCMS.Challenge.api_sign_in_setting/0` tells an unset value (`:unset`)
  and one `KilnCMS.Config.Env` could not read (`:unrecognized`) from an
  explicit `true` or `false`. `config/0` still reads anything but `true` as
  off, so an unreadable value never turns the check on silently.
- With a usable provider and sign-in challenges on, an unset or unreadable
  value logs one warning at boot
  (`KilnCMS.Challenge.api_sign_in_boot_warning/0`) and makes the
  **Human verification** posture check say **Review**, naming which. An
  explicit `false` is honoured, still as **Review**; an explicit `true`
  behaves as before.

**On the API door the 3-attempt account count is per address and client
range.** With `api_sign_in` on, the account axis there is spent per address
**and** client range (`AccountThrottle.spend_free_api_attempt/3`, the IPv4
address or IPv6 `/64`). Counted per address alone, failures from anywhere
make an app that signs its users in from its own servers draw a widget it
may not be able to show, and anyone can cause that for any address. A
sign-in that completes from a range clears that range's count
(`KilnCMS.Challenge.Gate.forgive_sign_in/2`). The browser keeps the
account-wide count.

**With an account-wide ceiling.** Per range alone, rotating ranges would get
three free attempts from each and could spend the account's whole budget
(20 a window, all doors), pausing the account, without meeting a check. So
the API door also asks once the account-wide count passes
`api_account_ceiling` (10), which `KilnCMS.Challenge.threshold/1` holds at
least one below the account's budget whatever the operator configures.

**The network axis on the API door is IPv6 only.** With `api_sign_in` on,
the API door reads the client network's failed sign-ins (the `/56`) for an
IPv6 client, and never for an IPv4 client. A `/24` is often shared (a cloud
provider's range, a carrier-grade NAT), so a neighbour's failures would make
every app in it draw a widget; an IPv6 `/56` is usually one customer, and
rotating addresses inside it is cheap. Installation-wide pressure is never
read on the API door (ADR 0116).

**A check this node could not run for an attempt asked only by crowd
pressure is decided as an outage.** The amendment of 2026-11-30 refuses an
`:overloaded` check. An attempt that neither the account's nor the address's
allowance asked for, and that only the client network or the installation
asked for, is now let through within `ip_closed_after` and the account's
budget instead, with the decision `:fail_open` or `:fail_closed`. Crowd
pressure can be kept up by anyone; refusing those attempts would let node
load refuse every sign-in while it lasts. An attempt either allowance asked
for is still refused.

**Rejected.** Flipping the default in 1.17.0 with a Breaking note (it breaks
third-party apps that sign people in with a password on every deployment
with a provider, with one release's notice); a per-range count without a
ceiling (above); reading an IPv4 `/24` on the API door (above).

## Amendment (2026-12-23, #2505): a site may bring its own provider and keys, for its forms only

[#2505](https://github.com/The-Verscienta/kiln_cms/issues/2505). One provider
account for the whole deployment means its key has to list every site's
domain, and every site's visitors are checked by an account the site doesn't
hold. A form's check protects only that site's inbox
([ADR 0021](0021-a-form-opts-in-to-human-verification-and-an-unverified-submission-is-held-not-refused.md)),
so the reason sign-in is deployment-wide does not apply to it.

**Decision.** `KilnCMS.CMS.SiteChallengeSettings`, one row per site, written by
its admin at `/editor/human-verification`, and read only through
`KilnCMS.Challenge.SiteSettings`. Sign-in and registration read
`KilnCMS.Challenge.config/0` and never that module, so the decision above
stands unchanged for them.

- **The operator's switch is a ceiling, their keys are a default.** With
  `CHALLENGE_FORMS=false` or the kill switch no form asks, a save that sets or
  changes keys is refused, and saved keys go unused
  ([ADR 0018](0018-a-site-may-only-lower-a-deployment-ceiling-refused-on-write-clamped-on-read.md)).
  Turning the check off for the site and removing its keys always work.
  Otherwise the site's keys win, and with no row the operator's apply as
  before.
- **A site may use its own keys when the operator has none.** So a site admin
  can put a provider's script on their own site's public pages on a deployment
  that never configured one. The provider is a closed list, the script reaches
  only pages that draw one of that site's forms, and never sign-in. An
  operator who doesn't want that sets `CHALLENGE_FORMS=false`.
- **`mode` is `:inherit` or `:off`; there is no "enabled" flag.** "The site's
  own" is a row with a provider. A separate flag would add states that
  contradict each other, such as enabled with no keys. `:off` keeps the keys,
  and removing the row is the way back to the operator's.
- **The secret is a write-only, Vault-encrypted column, with no env-var or file
  source.** On a hosted deployment the admin is a tenant. One who could name a
  variable or a file could have the operator's own secrets sent to a provider.
  Each secret is encrypted together with its provider's id, so one that ends up
  beside another provider's name reads as unusable instead of being sent there.
- **There is no per-site hostname list.** With its own keys a site's forms
  accept its own hosts and the operator's `CHALLENGE_HOSTNAMES`, not other
  sites' hosts: a token solved there was solved for somebody else's form. A
  headless front end still goes through the operator. The operator's keys keep
  the deployment-wide rule above, because one key covers every site.
- **Settings that can't be used are held.** An unreadable row, a provider that
  is gone, or a secret that doesn't decrypt or that Turnstile refuses, holds
  the entry (ADR 0021). It never reads as "not required", which would take the
  check off silently, and never as the operator's keys: a token solved with one
  account's key means nothing to another's, and the admin would not learn that
  anything is wrong. A page drawn while the row can't be read is not stored in
  a shared cache.
- **A missing table reads as "no row".** A rolling deploy can start a node
  before the migration has run. No site can have a row then, so holding every
  form's entries would be wrong.
- **A site's failures stay out of sign-in.** Form checks never opened the
  outage window, and still don't. The "test the keys" request notes and arms
  nothing, and refused reCAPTCHA answers are counted per key owner, so one
  site's wrong secret neither hides nor looks like the operator's.

**Rejected.** A per-site sign-in setting, for the reason above. Falling back to
the operator's keys, or to no check, when a site's can't be used. Letting the
site name its own hostnames: the operator's list is what vouches for a host the
deployment doesn't serve.
