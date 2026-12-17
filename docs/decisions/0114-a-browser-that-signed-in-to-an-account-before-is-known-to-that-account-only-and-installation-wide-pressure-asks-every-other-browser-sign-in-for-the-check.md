# 0114. A browser that signed in to an account before is known to that account only, and installation-wide pressure asks every other browser sign-in for the check

- **Status** — accepted (2026-12-17). Extends
  [ADR 0020](0020-human-verification-is-deployment-wide-and-fails-open-only-within-the-sign-in-budget.md),
  whose follow-up "a deployment-wide trigger on the overall sign-in failure
  rate" this is; see that record's "Amendment (1.17.0)" for what changed on
  `POST /api/auth/sign_in`.
- **References** — [#2249](https://github.com/The-Verscienta/kiln_cms/issues/2249)
  (human verification) and the failed sign-in count across accounts
  (`KilnCMS.Accounts.SignInVelocity`) it builds on.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Upgrade notes, Added, Changed and Deprecated
  ([long form](../changelog/unreleased.md#installation-wide-sign-in-check)).

## The problem

Kiln asks for a human-verification check on password sign-in once one
address has had 3 attempts, one client address 5 failed sign-ins, or one
network failed sign-ins on 10 different addresses. Someone guessing one
common password against many accounts, from many networks, stays under all
three: each address is tried once or twice, each client a few times, each
network on fewer than 10 addresses. The installation-wide count
(`sign_in_velocity_exceeded`, 50 unresolved addresses or 500 failures in a
15-minute window) sees it, but until now it only raised an alert.

Asking every sign-in for the check while that count is high would stop the
guessing, but it would also ask everyone else, every time, for as long as
anyone keeps the count up, which costs about 50 failed sign-ins on made-up
addresses per window. The people it would hurt most are the ones who sign in
every day from the same browser. So the check needs a way to tell "this
browser has signed in to this account before" from everything else, without
a server-side record of devices, without becoming a way to learn which
addresses have accounts, and without spreading from one account to another.

## Decision

### The known-device cookie

- **One cookie, up to three entries.** A browser sign-in that completed every
  factor (`KilnCMSWeb.AuthController.establish_session/5`, and the passkey
  ceremony in `KilnCMSWeb.PasskeyController`) writes
  `KilnCMSWeb.KnownDeviceCookie`. Each entry is
  `{user_id, email_digest, org_id, stamp, issued_at}`
  (`KilnCMS.Accounts.KnownDevice`), the newest first. Three covers a shared
  family computer or one person with two accounts.
- **Not written** for a first factor still waiting for its second, by
  `POST /api/auth/sign_in`, or when the remember-me cookie restores a session:
  that proves only that the browser was remembered. It is kept at sign-out:
  "this browser signed in to this account before" stays true.
- **It vouches only for the address it names, on the site it names.** An
  entry counts only when its `email_digest` (`AccountThrottle.digest/1`, the
  normalisation the sign-in limits key on) matches the address typed, under
  `Plug.Crypto.secure_compare/2`, and its `org_id` is the request's. Without
  the address match, a person could sign in once to an account of their own
  and then try other people's addresses from that browser free of crowd
  pressure. The org match keeps a value copied to another site's host from
  vouching there. Every request that reaches a sign-in page has an org
  (`KilnCMSWeb.Plugs.SetTenant` falls back to the default org, or refuses the
  host under strict host matching), so a cookie set on a site's host does not
  vouch on the main host, nor the other way round.
- **It lifts only crowd pressure.** The network and installation axes are
  lifted for that account. The account axis (3 attempts), the client-address
  axis (5 failures) and the account's budget (`AccountThrottle`, 20 a window)
  hold a recognised browser like any other. It admits nothing: a password is
  still checked.
- **Voided by a derived stamp, not a column.** `stamp` is the first 16 bytes
  of an HMAC-SHA256, keyed from `secret_key_base`, over
  `:erlang.term_to_binary({id, hashed_password, totp_confirmed_at,
  anonymized_at, email})`. A password change or reset, an authenticator-app
  reset or new enrolment, erasure and an email change each change it; a
  deleted account has no row. No migration, and nothing to keep in step.
  Passkeys and sessions are not in it.
- **Encrypted, not signed.** `Plug.Crypto.encrypt/4` (AES-GCM) under the
  endpoint's `secret_key_base` and a salt of its own. The value reaches the
  sign-in LiveView in its session, which sits in the page HTML and is signed
  but not encrypted; with `Phoenix.Token` the account id and address digest
  would be readable there. Its own salt keeps a token minted for anything
  else from decrypting here. Rotating `secret_key_base` voids every cookie,
  which only means those browsers are asked for the check under pressure.
  The `:browser_auth` scope is sent `Cache-Control: private, no-store`, so no
  cache keeps a page carrying one.
- **90 days.** As `Max-Age` and as `max_age` on decrypt, and per entry on its
  `issued_at`, because adding one account re-encrypts the others. Each
  completed sign-in issues a fresh value, so only a browser unused for 90
  days ages out.
- **Cookie attributes.** The remember-me cookie's
  (`KilnCMSWeb.SessionCookie.known_device_options/1`): `HttpOnly`,
  `SameSite=Lax`, `Path=/`, no `Domain`, and `Secure` with the `__Host-`
  prefix wherever the session cookie has it (`__Host-kiln_known_device`), so
  a sibling origin cannot plant one.
- **The same work for every address.** `KnownDevice.vouches?/4` always runs
  exactly one `Plug.Crypto.decrypt/4` (no cookie decrypts the empty string)
  and compares digests in memory. It reads an account's row (through the
  `:known_device_stamp` action, as the `:known_device` system actor) only for
  an entry that already names the address typed, which only the holder of a
  cookie for that account can arrange, and they already know it exists. The
  gate opens the cookie only under pressure, and pressure is read without the
  address. The sign-in page's preshow asks only whether the browser holds any
  entry for this site (`KnownDevice.entries?/3`), never whose.
- **Carried through the LiveView by hand.** `KilnCMSWeb.Plugs.SecurityContext`
  puts the raw value in the human-verification context as
  `:known_device_cookie`; `KilnCMSWeb.SignInLive` (its private `challenge_context/3`)
  rebuilds that map and copies the key across, or the LiveView door would
  silently ignore it.

### Installation-wide pressure

- **The alert's condition, shared.** `SignInVelocity.instance_over?/3` is
  the condition `KilnCMS.Security.SignInVelocityAlert` raises on and the one
  `SignInVelocity.instance_pressure/0` reads, so the two cannot drift. The
  operator's `instance_distinct` and `instance_failures` set both.
- **Hysteresis with no stored state.** Pressure is on while the current
  window **or the one before** is over. A window's counts start at zero at
  its boundary, so reading only the current window would switch the check
  off every 15 minutes. Tally rows outlive their window by
  `ThrottleStore.count_grace/0` (an hour); a `window` longer than that reads
  the current window only.
- **One read per node per five seconds.** `ThrottleStore.recent_window_sums/3`
  reads both windows in one statement. `SignInVelocity.Cache` keeps the
  answer in an `:atomics` slot created at boot; a compare-and-swap lets one
  caller refresh while every other uses the previous answer, and nobody
  waits. A crossing this node counts arms it at once
  (`SignInVelocity.arm_instance_pressure/0`). A read that cannot answer is no
  pressure, the direction that cannot lock anyone out.
- **Browser only, provider only.** Read where the gate already applies: a
  usable provider and `sign_in` not `:off`. With no provider the installation
  is counted and alerted on as before. `POST /api/auth/sign_in` never reads
  it: a headless client usually cannot draw the widget, and anyone who keeps
  the installation's failures up could otherwise make every app that signs
  people in through the API ask for a check it cannot show. Unlike the
  browser, the API has no known-device cookie to spare its regular users.
- **On by default, with a runtime switch.** `instance_challenge` on
  `KilnCMS.Accounts.SignInVelocity`, set by
  `KILN_SIGN_IN_INSTANCE_CHALLENGE`; `false` keeps the event and the alert
  and asks nothing. `KILN_CHALLENGE_DISABLED` remains the switch for all
  checks.
- **Read on every attempt the gate applies to.** Crowd pressure is read
  whatever the account and address axes say, and decides only when neither
  asked, so the work never depends on the address typed.
- **Crowd-only overload is decided as an outage.** A check this node could
  not run (`{:overloaded, reason}`) is refused, per ADR 0020's amendment of
  2026-11-30, except for an attempt asked for the check by crowd pressure
  alone, with the account's and the address's allowances unspent. That one
  is let through within `ip_closed_after` and the account's budget, as during
  a provider outage. Refusing it would turn a busy node into a refusal of
  every browser sign-in while pressure lasts, and pressure is something
  anyone can keep up. Admitting it gives up nothing the two allowances held
  before crowd pressure was read.
- **Said where operators look.** The `sign_in_velocity_exceeded` event gains
  `installation_challenge` (boolean), beside the existing `challenge`, whose
  three values describe the API door and are a documented contract; the
  alert's email says the check is on and how to turn it off. Telemetry on
  `[:kiln_cms, :sign_in, :velocity]` gains `:instance_pressure`,
  `:known_device` (with `axis`) and `:instance_pressure_state` (with `state`).

## Considered and rejected

- **A cookie that spares its browser on any account.** Sign in once to an
  account of one's own, then try everyone else's addresses from that browser
  free of crowd pressure. The cookie must name the address.
- **A stored device table.** A row per browser and account is personal data
  to retain, export and erase, a write on every sign-in, and a read keyed by
  something the browser sends. The derived stamp gives the same voiding with
  nothing stored.
- **`Phoenix.Token` for the value.** Signed only: the account id and address
  digest would be readable in the page HTML, where the LiveView session puts
  them.
- **Voiding on "Sign out everywhere" and "Sign out everyone".** Needs either
  a new column (`users.known_devices_revoked_at`, a migration) or reads of
  the site and instance sign-out watermarks on every check. The cookie signs
  nobody in and restores, for its own account only, what that account had
  before pressure; a password change, the remedy for an account someone else
  has used, voids it. Recorded as a residual in the threat model.
- **Asking the API sign-in under installation pressure.** It would make every
  app that signs people in through the API show a widget most cannot draw,
  on demand of whoever keeps the count up. The API keeps its per-account,
  per-address and (IPv6) per-network checks.
- **A new `challenge` value (`"browser_wide"`).** The three existing values
  are a documented contract that log filters read; a separate key adds
  without changing their meaning.
- **Refusing a crowd-only attempt when this node cannot run the check.**
  Turns node load into a lockout of every browser without a cookie for as
  long as pressure is kept up.
- **One installation-wide allowance of attempts admitted without a check.**
  Anyone could spend it, after which everyone is refused; the bounds that
  already exist (`ip_closed_after` per client address, the account's budget)
  are per client and per account, which is where the cost should fall.
- **Clearing the cookie at sign-out.** "Signed in here before" is the point,
  and a shared computer's next person is still held by every per-account
  limit.

## What it costs

- Anyone can keep installation-wide pressure on with about 50 failed sign-ins
  on made-up addresses per window. While it is on, a browser that cannot
  show the widget (no JavaScript, a content blocker, a site domain not on the
  provider's key) cannot sign in with a password unless it carries a cookie
  for that account. Passkeys, sign-in links, single sign-on and the operator's
  `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` remain.
- A cookie holder can tell, by being asked or not, whether that account's
  password, authenticator app, address or erasure state has changed since
  it signed in.
- Each node may be up to five seconds late switching the check on or off.
