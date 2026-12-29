# Human verification (CAPTCHA) at sign-in, registration and on forms

Kiln can ask for a human-verification check before a password sign-in or a
registration goes through (#2249). The check is drawn by a provider the
operator chooses: Cloudflare Turnstile (recommended), Google reCAPTCHA v2, or
one a plugin adds (see [Choose a provider](#choose-a-provider)). It is **adaptive**:
the check appears only when an attempt looks like part of a guessing run, so
most people never see it. It slows down password guessing and scripted
sign-ups without locking the real owner of an account out.

A site admin can also ask for the check on each public form, so scripted
submissions stop reaching the inbox. See [Public forms](#public-forms).

It is **off** until the operator configures a provider. Sign-in and
registration always use the operator's provider and keys. A site's public
forms use them too, unless a site admin sets the site's own
([A site's own keys](#a-sites-own-keys)), which works even when the operator
has no provider.

## Who sees a check, and when

With the defaults, a check is shown on:

- **Password sign-in**, once any of these is true:
  - the same email address has been tried **3** times in the last 15 minutes
    (a successful sign-in resets this), or
  - the visitor's IP address has had **5** failed password sign-ins in the
    last 15 minutes (successful sign-ins do not count). An IPv6 visitor is
    counted by the `/64` their address is in, because a device's IPv6 address
    changes within its `/64` under privacy extensions, or
  - the visitor's network (the IPv4 `/24`, or the IPv6 `/56`) has had failed
    password sign-ins on **10** different email addresses in the last 15
    minutes, and none of those addresses has signed in since, or
  - the whole installation is past the failed sign-in alert's thresholds
    (**50** email addresses with a failure none of them has resolved, or
    **500** failures, in this 15-minute window or the one before).

  The last two are about the crowd, not the visitor: they apply on
  `/sign-in`, and the network one also on `POST /api/auth/sign_in` from an
  IPv6 client when that endpoint is challenged. A browser that has signed in
  to the address being typed before, on the same site, is not asked for
  either. See
  [Failed sign-ins across many accounts](#failed-sign-ins-across-many-accounts)
  and [Browsers that signed in before](#browsers-that-signed-in-before).

  The next attempt then needs the check. The email address counts what was
  typed, whether or not an account exists for it, so the check never tells
  anyone which addresses have accounts.
- **Registration**, once the visitor's IP address has made **2** registration
  attempts in the last hour. The operator can also make registration ask
  **always**, or never.

A check is **never** asked for on these ways in, which stay open as the
accessible alternative for anyone who cannot complete one:

- passkeys,
- a sign-in link by email (magic link),
- password reset,
- the two-factor code prompt (`/sign-in/verify`),
- single sign-on, a site's own or the operator's,
- accepting an invitation.

The headless `POST /api/auth/sign_in` is **not** challenged unless the operator
turns it on with `CHALLENGE_API_SIGN_IN` (see [For API clients](#for-api-clients)).
That default is due to change: a later release will challenge it whenever a
provider is configured, so set `CHALLENGE_API_SIGN_IN` to `true` or `false`
now.

The setting for sign-in and registration is the operator's and applies to the
whole deployment. A site admin cannot turn it off or change the thresholds
for one site, because an account is global: the same person signs in on every site they belong to, so a
site with the check off would be the door every other site's accounts are
guessed through. See
[ADR 0020](decisions/0020-human-verification-is-deployment-wide-and-fails-open-only-within-the-sign-in-budget.md).

## What people see

On `/sign-in`, after an attempt that needed a check, the form shows the
widget above the **Sign in** button with one of these lines:

| Line | Meaning |
|---|---|
| Complete the human-verification check below, then sign in again. | The attempt needed a check and had none. The password was not checked. |
| Complete the human-verification check below, then register again. | The same, on `/register`. |
| The human-verification check didn't pass. Complete it again. | The provider refused the token: wrong, expired, already used, or solved on another site. |
| The human-verification check is unavailable right now. Try again in a moment. | Either the provider is down and this attempt is past the point where Kiln lets sign-ins through without a check (see [When the provider is down](#when-the-provider-is-down)), or this server could not run the check (see [When this server cannot run the check](#when-this-server-cannot-run-the-check)). |

None of them says the password was wrong, because it was not checked.

Under the widget, a status line reads "Loading the human-verification check…",
then "Check complete." once it is solved, or "The check expired. Complete it
again." if it sat too long. If the widget cannot load (blocked by a browser
extension or a network filter), it reads "The human-verification check could
not load." and offers another way in. That line names only the ways this site
offers:

- on sign-in, a passkey (always), a sign-in link by email (when magic links are
  enabled), and the site's single sign-on (when it has one), for example "Can't
  complete the check? Use a passkey or email yourself a sign-in link.";
- on registration, "Can't complete the check? Ask a site administrator to
  invite you instead."

When it was the provider's script that never loaded or never became ready
(what a content blocker looks like), a last line names the hosts to allow:
"If you use a content blocker, allow challenges.cloudflare.com." With
reCAPTCHA it names www.recaptcha.net and www.gstatic.com; with a plugin's
provider, the hosts its script and frame come from. An error from the widget
itself, such as a blocker that stops only the provider's frame, shows the
first two lines without it.

Every submit uses up the token, so after any refused attempt the widget is
drawn fresh.

The widget is also shown from the moment the page loads when Kiln already
knows it will be needed: the visitor's address is past its threshold, the
visitor's network or the whole installation is past its thresholds and the
browser has not signed in on this site before
([Browsers that signed in before](#browsers-that-signed-in-before)),
registration is set to **always**, or a form submitted without JavaScript was
refused (the page then opens at `/sign-in?challenge=1` or
`/register?challenge=1` with the reason as a message at the top).

The check needs JavaScript. Without it the page shows "This check needs
JavaScript." and the same fallback line.

## Choose a provider

The operator picks one provider for the whole deployment with
`CHALLENGE_PROVIDER`. A site admin may pick another for their own site's forms
([A site's own keys](#a-sites-own-keys)). Two are built in, and a plugin can
add more:

| Provider | `CHALLENGE_PROVIDER` | What a visitor does | What the page's Content-Security-Policy gains | Where Kiln's server sends tokens |
|---|---|---|---|---|
| Cloudflare Turnstile (recommended) | `turnstile` | Usually nothing: most checks finish without a click | `https://challenges.cloudflare.com` in `script-src` and `frame-src` | `challenges.cloudflare.com` |
| Google reCAPTCHA v2, "I'm not a robot" checkbox | `recaptcha` | Ticks the box, and sometimes solves an image puzzle | `https://www.recaptcha.net/recaptcha/` and `https://www.gstatic.com/recaptcha/` in `script-src`; `https://www.recaptcha.net/recaptcha/` in `frame-src` | `www.recaptcha.net` |
| A plugin's provider | the id the plugin gives it | Whatever its widget asks | The sources the provider declares | Wherever the provider sends them |

Turnstile is recommended because it asks less of everyone:

- **Of visitors.** Most people never click anything. reCAPTCHA v2 always
  shows a checkbox, so on a public form the visitor has to tick it before
  sending.
- **Of the page policy.** Turnstile adds one origin that serves nothing but
  the widget. reCAPTCHA adds two.
- **Of the tokens.** A Turnstile token is bound to what it was solved for
  (sign-in, registration or a form), so one solved on a form cannot be spent
  on sign-in. A reCAPTCHA v2 token carries no such binding: within its two
  minutes, it can be spent once on any of this deployment's checks.
- **Of the operator.** A wrong Turnstile secret is reported as a wrong
  secret, so the log names it. Google answers a wrong reCAPTCHA secret the way
  it answers a bad token, so Kiln can only infer it. As both answer today,
  every check is refused until the secret is right (see
  [What can go wrong](#what-can-go-wrong)).

Choose reCAPTCHA when the deployment already holds reCAPTCHA keys or cannot
use Cloudflare. Kiln loads it from `www.recaptcha.net`, never from
`www.google.com`: that origin also serves JSONP endpoints, which would let an
injected script get round a strict page policy. reCAPTCHA v3 is not
supported: it passes or fails on a score Kiln would have to guess, and offers
the visitor no step to fix a low one. See
[ADR 0022](decisions/0022-a-challenge-provider-is-a-plugin-contract-and-the-core-enforces-its-claims.md).

## Turn on human verification

These steps set up Turnstile. For reCAPTCHA, follow
[Turn on reCAPTCHA](#turn-on-recaptcha) instead; for a plugin's provider,
[Use a provider from a plugin](#use-a-provider-from-a-plugin).

You need access to the deployment's environment variables and a Cloudflare
account (Turnstile is free). Before you start, list every host your sign-in
pages are served on: `PHX_HOST` (or `TENANT_BASE_HOST` if you set it), each
site's subdomain and custom domain, and, if you set `KILN_CONSOLE_HOST`, that
host and `<slug>.<console host>` for each site.

Every node must also be able to look up the provider's host. If one can't, the
sign-ins and registrations that need a check on that node are refused, not let
through. [Check each node's lookup](#check-that-each-node-can-look-up-its-provider)
first.

1. In the Cloudflare dashboard, open **Turnstile** and add a widget. Add every
   host from your list to its hostnames. A host that is missing from the list
   makes the widget fail to load on that host.
2. Copy the widget's **site key** and **secret key**.
3. Set these on every node, then restart:

   ```sh
   CHALLENGE_PROVIDER=turnstile
   CHALLENGE_SITE_KEY=0x4AAAAAAA...
   CHALLENGE_SECRET_KEY=0x4AAAAAAA...
   ```

   To keep the secret out of the environment, mount it as a file and set
   `CHALLENGE_SECRET_KEY_FILE=/run/secrets/challenge_secret` instead. The file
   wins when both are set.
4. Check that the sign-in page now allows Cloudflare's script:

   ```sh
   curl -sI https://cms.example.com/sign-in | grep -i content-security-policy
   ```

   The header's `script-src` and `frame-src` now end with
   `https://challenges.cloudflare.com`. Before step 3 they did not mention it.
5. Sign in with a wrong password four times in a row with the same email
   address. The fourth attempt is refused with "Complete the
   human-verification check below, then sign in again." and the widget
   appears. Solve it and sign in with the right password.

   If a solved check is refused with "didn't pass" every time, look in the log
   for "the provider says the secret key is wrong".

Sign-in and registration are both `adaptive` once all three of provider, site
key and secret are set. To change that:

```sh
CHALLENGE_SIGN_IN=off            # off | adaptive
CHALLENGE_REGISTRATION=always    # off | adaptive | always
```

To switch everything off at once without removing the keys (for example while
the provider has an incident), set `KILN_CHALLENGE_DISABLED=1` and restart:
nothing is required anywhere, no widget is drawn and the page policy goes back
to what it was.

Every variable is listed in
[Environment variables](environment-variables.md#human-verification-2249).

### Turn on reCAPTCHA

You need access to the deployment's environment variables and a Google
account. Make the same list of hosts, and the same lookup check, as for
Turnstile above.

1. In Google's reCAPTCHA admin console, create a key of type **reCAPTCHA
   v2**, **"I'm not a robot" Checkbox**, and add every host from your list
   to its domains. Kiln accepts v2 checkbox keys only: a v3 key's answers
   carry a score, and Kiln refuses every one of them.
2. Copy the key's **site key** and **secret key**.
3. Set these on every node, then restart:

   ```sh
   CHALLENGE_PROVIDER=recaptcha
   CHALLENGE_SITE_KEY=6Lc...
   CHALLENGE_SECRET_KEY=6Lc...
   ```

   `CHALLENGE_SECRET_KEY_FILE` works here too.
4. Check the sign-in page's policy:

   ```sh
   curl -sI https://cms.example.com/sign-in | grep -i content-security-policy
   ```

   `script-src` now ends with
   `https://www.recaptcha.net/recaptcha/ https://www.gstatic.com/recaptcha/`,
   and `frame-src` with `https://www.recaptcha.net/recaptcha/`. Nothing else
   changes, and `www.google.com` is never added.
5. If the server's outbound traffic is filtered, allow `www.recaptcha.net`
   on port 443. Kiln verifies tokens at
   `https://www.recaptcha.net/recaptcha/api/siteverify`, so that is the only
   host it needs; it never calls `www.google.com`.
6. Sign in with a wrong password four times with the same email address.
   The fourth attempt is refused with "Complete the human-verification check
   below, then sign in again." and the checkbox appears. Tick it (and solve
   the puzzle if one opens), then sign in with the right password.

   If a ticked checkbox is refused with "didn't pass" every time, the secret
   is probably wrong. Google answers a wrong secret the same way as a bad
   token, so Kiln can only infer it: when Google has refused every one of
   at least 20 checks on a node in one 5-minute window, that node logs a
   warning naming `CHALLENGE_SECRET_KEY` (see
   [What can go wrong](#what-can-go-wrong)).

The visitor's browser loads the widget's own content inside its frame (fonts
from `fonts.gstatic.com`, for example) under the frame's policy, not your
page's, so the page policy needs nothing more.

### Use a provider from a plugin

A plugin can contribute a provider (`Kiln.Challenge.Provider`, in
`kiln_plugin` 1.4). Installing the plugin changes nothing: the provider is
used only once you name it.

1. Install and register the plugin as its README says, and find the
   provider's id there (for example `my_captcha`).
2. Set it, with the site key and secret the provider gave you:

   ```sh
   CHALLENGE_PROVIDER=my_captcha
   CHALLENGE_SITE_KEY=...
   CHALLENGE_SECRET_KEY=...
   ```

3. Check it before you deploy, with the same variable set:

   ```sh
   CHALLENGE_PROVIDER=my_captcha mix kiln.plugins.doctor
   ```

   It ends with `N plugin(s) OK: ...` when the provider is installed under
   that id and meets the provider contract. Otherwise it stops with
   "Plugin configuration problems:" and one line per problem, for example
   `CHALLENGE_PROVIDER names "my_captcha", which no installed provider
   answers to`. A value that is not shaped like an id at all, such as
   `Bad Id!`, is a problem too: `CHALLENGE_PROVIDER is "Bad Id!", which is
   not a provider id: turnstile, recaptcha or a plugin's (a-z, 0-9, _). Kiln
   ignores it, so it selects no provider`.
4. Restart. On the System page (`/editor/system`, platform admins only),
   open the plugin's **What it adds** under **Plugins**. Its
   **Human-verification providers** list shows the provider with "In use
   (CHALLENGE_PROVIDER=my_captcha)" beside it. A provider that is named but
   is missing its site key or secret shows "Selected
   (CHALLENGE_PROVIDER=my_captcha), but a site key or secret is missing":
   nothing is required until both are set. A provider that is installed but
   not named shows "Installed as my_captcha, not selected". While the kill
   switch (`KILN_CHALLENGE_DISABLED`) is on, no provider shows as selected.
5. If the boot log warns "A human-verification provider posts its token as
   ..., which the request log does not filter", add that field to
   `:filter_parameters` (see [Privacy](#privacy)).

Kiln checks the provider once, when it is first needed, and uses it only if
it passes. A provider id nobody installed, or a provider that fails the
check, leaves human verification **off**, with a boot warning, exactly as if
no provider were named. The built-in ids `turnstile` and `recaptcha` always
mean the built-ins, whatever a plugin declares.

Kiln, not the provider, decides whether a token counts: the provider reports
the hostname (and, if it has one, the action) a token was solved for, and
Kiln applies the same hostname rule as for the built-ins. A provider that
reports no hostname has every token refused while hostnames are checked.
Writing a provider: *Human-verification providers* in [Plugin extensibility](plugin-extensibility.md).

### Thresholds and timeouts

These are not environment variables. Set them in your project's Elixir config
if the defaults do not suit you:

```elixir
config :kiln_cms, KilnCMS.Challenge,
  account_threshold: 3,                  # attempts on one email address
  api_account_ceiling: 10,               # see "For API clients"; always below the account's budget of 20
  ip_threshold: 5,                       # failed sign-ins from one IP address (an IPv6 /64)
  ip_window: :timer.minutes(15),
  ip_closed_after: 20,                   # see "When the provider is down"; ip_threshold * 4 when unset
  registration_threshold: 2,             # registrations from one IP address
  registration_window: :timer.hours(1),
  deadline: 3_000,                       # ms for the whole verification call
  connect_timeout: 1_000,
  receive_timeout: 2_000,
  outage_window: :timer.seconds(60),
  outage_probe: true,                    # see "When the provider is down"; false turns it off
  outage_probe_interval: :timer.seconds(30),  # at most one probe per node in this many ms
  send_remote_ip: false,                 # send the visitor's IP to the provider
  verify_hostname: true
```

The window for `account_threshold` and `api_account_ceiling` is the account
sign-in budget's window (15 minutes), not `ip_window`. `api_account_ceiling`
is held at least one below the account's sign-in budget (20 attempts by
default), so with that budget a larger value is lowered to 19. `outage_probe_interval` is never shorter than twice
`deadline` (6 seconds with the default), so one probe has always finished
before the next may start; a smaller value is raised to that. `deadline` also
limits how long a check waits for a free outbound request slot: at most a third
of it, and never more than 500 ms, counted from when the check starts (see
[When this server cannot run the check](#when-this-server-cannot-run-the-check)).

One more key belongs in `config/dev.exs` only, where Kiln already sets it:
`test_keys: true` lets Cloudflare's test keys pass on a development machine
(see [Trying it on a development machine](#trying-it-on-a-development-machine)).
A release ignores it and warns at boot.

## Failed sign-ins across many accounts

Besides the per-account and per-address counts above, Kiln counts failed
password sign-ins across accounts: per network and for the whole
installation. It is a monitoring signal that can also ask for the check. It
never refuses a sign-in by itself, and it is counted whether or not a
provider is configured; without one it only records and alerts.

### What is counted

- **Which failures.** A password sign-in that failed on the credentials: a
  wrong password, or an email address with no account. Both are counted the
  same way, so the count says nothing about which addresses have accounts.
  An attempt refused for want of a check, or refused because the account's
  sign-in budget is spent, is not counted. Failures on `/sign-in` and on
  `POST /api/auth/sign_in` both count.
- **Counted three ways.** Per email address as typed (`Bob@example.com` and
  `bob@example.com` are one address), per network, and across the
  installation. A network is the visitor's IPv4 `/24` or IPv6 `/56`; an
  IPv4-mapped IPv6 address counts as its IPv4 address. Many failures on one
  address count once toward the address counts below; each one still counts
  toward the installation's total of failures.
- **Resolved, not forgotten.** A failure is resolved when the same email
  address then signs in: the password is right (the first step of a two-step
  sign-in counts), a password reset is completed, the second factor is
  accepted, or a passkey signs in. Resolving it from another network resolves
  it for the installation but not for the network it failed from. Signing in
  to an account that never failed resolves nothing. So forty people behind
  one office network who each mistype once and then sign in leave that
  network at zero.
- **Not a network.** Loopback, private (`10.0.0.0/8`, `172.16.0.0/12`,
  `192.168.0.0/16`), the shared address space inside a carrier-grade NAT
  (`100.64.0.0/10`), unique-local (`fc00::/7`) and link-local addresses, and
  every range in `TRUSTED_PROXIES`, are never counted as a network: such an
  address is usually a proxy's, and one network would then be everyone.
  Failures from them still count for the installation. The public address a
  carrier-grade NAT presents is an ordinary address, and its `/24` is a
  network like any other.

The counts live in fixed 15-minute windows on the database clock, like the
other sign-in counts. When the database cannot answer, each node counts on
its own until it can.

### What it does

| When, in one 15-minute window | What happens |
|---|---|
| A network has failed sign-ins on **10** different email addresses that none of them has resolved | On `/sign-in`, every password sign-in from that network needs the check, and the widget is shown from the moment the page loads to a browser with no known-device cookie for this site. On `POST /api/auth/sign_in`, while `CHALLENGE_API_SIGN_IN` is on, a sign-in from an IPv6 client in that `/56` needs it too; an IPv4 client is never asked for its network there ([For API clients](#for-api-clients)). |
| The installation has **50** different email addresses with an unresolved failure, or **500** failures in all | The instance security log records **Failed sign-ins across many accounts** (`sign_in_velocity_exceeded`), at most once per window across every node, and every platform admin gets the platform alert `sign_in_velocity`, at most once an hour. The installation is now under pressure: every password sign-in on `/sign-in` needs the check (see below). `POST /api/auth/sign_in` is never asked because of it. |

Both apply only where the check applies at all: a usable provider, with
`CHALLENGE_SIGN_IN` not `off`. With no provider, failures are counted and
alerted on and nothing is asked. Neither applies to a browser that has
signed in to the address being typed before
([Browsers that signed in before](#browsers-that-signed-in-before)), and
neither refuses anything: a sign-in that solves the check goes on to the
password as usual.

Failures on the API count toward a network and toward the installation
like the browser's, so they can make `/sign-in` ask for the check.

### Installation-wide pressure

While the installation is past either threshold, in the current 15-minute
window **or the one before it**, every password sign-in on `/sign-in` and
through the no-JavaScript form needs the check, unless the browser carries a
known-device cookie for the address typed. The widget is shown from the
moment the page loads to a browser with no known-device cookie for this
site.

- **When it starts.** On the node that counted the crossing, at once. Each
  other node reads the totals again at most every 5 seconds, so it follows
  within that time.
- **When it ends.** Counting the window before is what keeps the check from
  stopping at every window boundary, when the new window's counts start at
  zero. So it ends at the start of the second window after the last one past
  a threshold: only after a whole 15-minute window below both. A `window`
  set longer than an hour reads only the current window, because older rows
  may already be gone; the check then ends with the window it was over in.
- **Turn it off.** Set `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` and restart.
  The event and the alert carry on as before; only the check stops. It is on
  by default. An unrecognized value is ignored with a boot warning, and the
  default kept.
- **When this server cannot run the check.** A sign-in asked for the check by
  the installation or its network alone, with the address's and the client
  address's own counts both under their thresholds, is not refused when this
  node cannot run the check (see
  [When this server cannot run the check](#when-this-server-cannot-run-the-check)).
  It gets the treatment of a provider outage instead: it goes through until
  its client address reaches `ip_closed_after` (20) failed sign-ins, and
  within the account's budget.

**What it costs.** Anyone can keep the installation past its thresholds
with about 50 failed sign-ins on made-up addresses every 15 minutes, and so
keep the check on for everyone without a known-device cookie. Someone whose
browser cannot show the widget (JavaScript off, a content blocker that stops
the provider, or a site whose domain is not registered with the provider's
key) then cannot sign in with a password. Their ways in are a browser that
signed in before, a passkey, a sign-in link by email or single sign-on
where the site offers them, or, for the operator,
`KILN_SIGN_IN_INSTANCE_CHALLENGE=false`. Before relying on
it, check that every site's domain is on the provider's key.

### Browsers that signed in before

A browser that completes a sign-in gets a **known-device cookie**. While the
network or the installation is under pressure, that browser is not asked for
the check when it signs in to the same account on the same site again.

- **Who gets it.** A browser that completed every step of a sign-in: a
  password (and the second factor, when the account has one), a passkey, a
  sign-in link by email, single sign-on, a completed password reset. Not a
  password still waiting for its second factor, not `POST /api/auth/sign_in`,
  and not a session restored from the remember-me cookie.
- **What it vouches for.** Only the email address of the account it was
  issued for (`Bob@example.com` and `bob@example.com` are one address), and
  only on the site it was issued on. Typing any other address in that
  browser gets the same treatment as a browser with no cookie. It holds up to
  three accounts, most recent first, for a shared computer or a person with
  two accounts.
- **What it lifts.** Only the two crowd-level checks above: the network's and
  the installation's. The check for an email address with 3 attempts, the
  check for a client address with 5 failed sign-ins, and the account's
  sign-in budget of 20 attempts all still apply to it.
- **How long.** Each account in it is recognised for 90 days from that
  browser's last completed sign-in to that account; each completed sign-in
  renews it. Signing out keeps it.
- **What makes it worthless.** A password change or reset, an authenticator
  app (TOTP) reset or new enrolment, the account being erased or deleted,
  and a change of the account's email address. Rotating `SECRET_KEY_BASE`
  makes every one worthless at once.
- **What doesn't.** Adding or removing a passkey, **Sign out everywhere** on
  the account, and a site's **Sign out everyone** (or the operator's sign-out
  on every site). They end sessions, and this cookie signs nobody in. To stop
  a browser being recognised for an account, change the account's password.

A browser that is no longer recognised is simply asked for the check, like
any other. Nothing is stored on the server; what the cookie holds is in
[Privacy](#privacy).

### Respond to a failed sign-in alert

You need to be a platform admin.

1. The alert arrives as a bell notification in the default site's console,
   "Failed sign-ins on many accounts across the installation", and an email
   whose subject is "Security alert on (site name): Failed sign-ins on many
   accounts across the installation", naming the default site. Its link
   opens the instance security log. When the crossing also turned on the
   installation-wide check, the email says so: "Until failed sign-ins stay
   below the thresholds for a whole counting window, sign-ins in the browser
   are asked to prove they're human, except from a browser that signed in to
   that account before. Set KILN_SIGN_IN_INSTANCE_CHALLENGE=false to keep the
   alert without the check."
2. Open **Security log**, then **Instance log**
   (`/editor/instance-security-log`). Set **Event** to **Failed sign-ins
   across many accounts**. Each row has these details:
   - `failures`: failed sign-ins across the installation in the window so
     far;
   - `distinct`: email addresses with an unresolved failure, present only
     when that count is the one that crossed its threshold;
   - `window_minutes`: the length of the window (15);
   - `challenge`: the challenge configuration in effect for each door.
     `enforced` means a usable provider with `POST /api/auth/sign_in`
     challenged too: `/sign-in` is checked for its account, address and
     network, and the API per account and client range, address, and (for
     IPv6 clients) network; `api_exempt` means the browser is challenged and
     the API is not (`CHALLENGE_API_SIGN_IN` not on); `no_provider` means
     nothing can be challenged (no usable provider, or
     `CHALLENGE_SIGN_IN=off`);
   - `installation_challenge`: `true` when this crossing puts browser
     sign-ins behind the check
     ([Installation-wide pressure](#installation-wide-pressure)), `false`
     when it cannot: no usable provider, `CHALLENGE_SIGN_IN=off`, or
     `KILN_SIGN_IN_INSTANCE_CHALLENGE=false`. Absent on events recorded
     before this release.

   The event names no address, network or account.
3. If `installation_challenge` is `true`, people signing in on `/sign-in`
   from a browser that has not signed in to their account before now see the
   widget until the installation has been below both thresholds for a whole
   window. That is usually all you need to do. If people report that they
   cannot complete the check (for example a site whose domain is not on the
   provider's key), either fix that, or set
   `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` and restart to keep only the
   alert.
4. If `challenge` is `no_provider`, nothing slows the failures down beyond
   each account's own sign-in budget. Set up a provider:
   [Turn on human verification](#turn-on-human-verification).
5. If `challenge` is `api_exempt` and every client that signs in through the
   API can draw the widget, set `CHALLENGE_API_SIGN_IN=true` (see
   [For API clients](#for-api-clients)). The API sign-in then gets the
   per-account, per-address and IPv6 network checks; it never gets the
   installation-wide one.
6. Open each site's **Security log** to see the failed sign-ins themselves
   (**Failed sign-in**, `sign_in_failed`), which carry the client address.

An installation that serves many people can cross these thresholds in
normal use. A platform admin can turn the alert off on **Security alerts**
(see [security-alerts.md](security-alerts.md#turn-off-alerts-for-failed-sign-ins-across-many-accounts));
the instance log keeps recording the event. Turning the alert off does not
turn the installation-wide check off: that is
`KILN_SIGN_IN_INSTANCE_CHALLENGE`.

### Change the failed sign-in thresholds

These are not environment variables either. Set them in your project's
Elixir config:

```elixir
config :kiln_cms, KilnCMS.Accounts.SignInVelocity,
  window: :timer.minutes(15),       # the counting window
  network_challenge: 10,            # unresolved addresses from one network before /sign-in asks
  instance_distinct: 50,            # unresolved addresses across the installation before the alert
  instance_failures: 500,           # failed sign-ins across the installation before the alert
  instance_challenge: true,         # ask /sign-in for the check while past either; KILN_SIGN_IN_INSTANCE_CHALLENGE sets it
  cache_ms: :timer.seconds(5)       # how long each node keeps its reading of the installation's totals
```

A threshold that is not a positive whole number is ignored and the default
used; `cache_ms` takes `0` (read the totals on every sign-in) and ignores
anything else that is not a whole number. `instance_challenge` is off only
when it is `false`. The two alert thresholds are also the installation-wide
check's: one setting moves both. The alert is never sent more than once an hour, or once per `window`
when that is longer. While a check is on, or no provider is set, the
thresholds in effect are in the facts of the **Human verification** check
in the [posture JSON](security-posture.md#monitor-the-posture-from-a-script):
`failed_sign_in_network_threshold`, `failed_sign_in_instance_threshold`,
`failed_sign_in_instance_failures` and `failed_sign_in_window_minutes`.

### What can go wrong with the failed sign-in count

| You see | Meaning |
|---|---|
| Everyone on one office or school network gets the check on `/sign-in`, though each person only signs in | Ten or more different email addresses failed from that network in the window and haven't signed in since: from people there, or from a script using the same `/24`. The check stops once enough of them sign in, or when the window ends. Passkeys and sign-in links never ask. |
| Everyone everywhere gets the check on `/sign-in`, except in browsers that signed in to their account before | The installation is past its thresholds ([Installation-wide pressure](#installation-wide-pressure)). The instance log has a **Failed sign-ins across many accounts** event with `installation_challenge` `true`. It ends after a whole 15-minute window below both thresholds; `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` stops it sooner. |
| Someone cannot sign in with a password while the installation is under pressure, and the page says "The human-verification check could not load." | Their browser cannot show the widget: JavaScript off, a content blocker, or a site domain the provider's key does not list. They can use a passkey, or a sign-in link or single sign-on where the site offers them. Add the domain to the provider's key if that is the cause. |
| Everyone everywhere gets the check on `/sign-in`, in every browser | Kiln sees every visitor at one public address: a proxy or load balancer in front of it that Kiln does not trust, so it reads the proxy's address. List the proxy in `TRUSTED_PROXIES` (or set `CLIENT_IP_HEADER` on a platform that has one); see [environment-variables.md](environment-variables.md). |
| The network check never applies, though the installation alert fires | Kiln sees visitors at a private address or one in `TRUSTED_PROXIES`, which are never a network. The same fix as the row above gives Kiln the visitors' own addresses. |
| The alert never arrives | It was turned off on **Security alerts**, or security alerts are off for the deployment. The instance log still records the event. If the log has no event either, look for "Security alerts: the failed sign-in signal was not recorded (...)" in the application log. |
| A browser that signed in last week is asked for the check again | Its known-device cookie no longer vouches: the password was changed or reset, the authenticator app was reset or enrolled again, the email address changed, `SECRET_KEY_BASE` was rotated, the browser cleared its cookies, or the address typed differs from the account's. Or the address or the account has had too many attempts, which the cookie does not lift. Signing in once with the check issues a new cookie. |

## When the provider is down

A token the provider **refused** never gets through. A token the provider
**could not check** is different: a timeout (the whole call is given 3
seconds), a network error, a `5xx` or `429` answer, an answer that is not the
expected JSON, a secret that cannot be read (a missing file, say), or a secret
the provider reports as wrong. Refusing every sign-in then would let a provider
outage lock everyone out, so Kiln lets the attempt through to the password
check, within two limits:

- **The account's own sign-in budget** (20 attempts per 15 minutes on one
  address) still applies, as it always does.
- **An IP address with 20 failed sign-ins in 15 minutes** (`ip_closed_after`)
  is refused instead, with "The human-verification check is unavailable right
  now." This is the line an attacker cannot ride an outage past.

Registration is let through the same way, bounded by the registration rate
limit (5 a minute per address).

When the widget's own script cannot load, the browser has no token to send. A
missing token is normally a refusal. But for 60 seconds after a node has seen
the provider fail (`outage_window`), that node treats a missing token as the
provider being down too, with the same limits. Otherwise a real visitor whose
widget would not load would be refused, while an attacker sending a junk token
(which also comes back "unavailable") would get through. Each node keeps its
own memory of the outage.

A check that this server could not run is neither, and nor is one whose lookup
of the provider's host failed. See
[When this server cannot run the check](#when-this-server-cannot-run-the-check).

### When nothing has seen the provider fail yet

In a total outage the widget's script usually fails along with the provider,
so nobody sends a token, nothing reaches the provider, and no node would ever
see it fail. Every sign-in that needed a check would be refused for want of
one. So when a sign-in or registration that needs a check arrives with no
token, and the node has not seen the provider fail, Kiln asks the provider
itself whether it is up:

- **The probe** is a verification request for a token that cannot be genuine
  (`kiln-outage-probe`), sent from the server to the provider's usual
  verification URL. A provider that is up refuses it, and the attempt is
  refused as before: "Complete the human-verification check below, then sign
  in again." A provider that times out (the 3-second `deadline`), cannot be
  reached, answers `5xx` or `429`, answers something that is not the expected
  JSON, or reports a wrong secret in a `200` answer (Cloudflare uses a `400`,
  which is a refusal), or a secret that cannot be read
  (no request is sent then), starts the 60-second `outage_window`
  above. That attempt then goes on to the password check (a registration is
  let through), with the same limits as any other attempt during an outage.
- **A probe this server could not run never starts the window.** The attempt is
  refused as before. It still counts as that node's one probe for the 30
  seconds. See
  [When this server cannot run the check](#when-this-server-cannot-run-the-check).
- **At most one probe per node every 30 seconds** (`outage_probe_interval`).
  Only one request sends it; every other request in the meantime gets its
  answer at once, without waiting. The one that sends it waits for the answer,
  up to the 3-second `deadline`.
- **No probe while the provider is clearly answering.** If the provider gave a
  real answer (a pass or a refusal) to a sign-in or registration on this node
  within the interval, no probe is sent. An answer to a public form does not
  count, because anyone can post one.
- **No probe for an IP address past `ip_closed_after`.** An outage would
  refuse its sign-in anyway.
- **No probe for public forms.** A form holds a tokenless submission for
  review whatever the provider says (see
  [What happens to each submission](#what-happens-to-each-submission)).
- **Built-in providers only.** Turnstile and reCAPTCHA are probed. A plugin's
  provider is never called for a token nobody sent, so with one a total
  outage still refuses tokenless attempts until a submitted token comes back
  unavailable.

The probe adds no new way past the check. It is the same request an attacker
could send by submitting a junk token, and it starts the outage window only
when that junk token would itself have been let through at that moment.

The cost is a short delay before a node notices an outage: up to 30 seconds
after its last probe or its last real answer, tokenless attempts are refused as
usual. Each node probes on its own, and a restarted node may probe at once.

To turn the probe off and go back to waiting for a submitted token to fail,
set `outage_probe: false` (see [Thresholds and timeouts](#thresholds-and-timeouts)).

A wrong secret is a refusal, not an outage, as Cloudflare and Google answer
one today: nobody gets through, and nothing is let through within these limits
either. Cloudflare names the secret in a `400` answer, so the log says so at
once. Should a provider name it in a `200` answer instead, Kiln counts that as
the provider being unavailable: sign-ins are let through within these limits,
and the log says "could not use its secret key". Google reports a wrong reCAPTCHA secret with the same code as a bad
token, so there Kiln logs it only after many refusals
([What can go wrong](#what-can-go-wrong)).

## When this server cannot run the check

A check can also fail on Kiln's own side, before the provider has had a fair
chance to answer. That doesn't show that the provider is down, so Kiln doesn't
treat it as an outage, and it never starts or extends the 60-second
`outage_window`. The log and the metrics name one of four reasons:

| Reason | What happened | What to look at |
|---|---|---|
| `busy` | Kiln had no room to start the check, or its task supervisor was not running. Or the check was stopped, for example with that supervisor, or at its deadline before it could ask the provider. | The node's load, and whether it is restarting. With a plugin's provider, also the plugin's own log lines: if a process its check is linked to stops, that can be reported as `busy` too. |
| `too_many_outbound_requests` | The check had to wait for one of the node's outbound request slots, and didn't get an answer. | What else the node is sending requests to. |
| `lookup_unavailable` | The lookup of the provider's host failed, or didn't finish. Or it took so long that the check then ran out of time or crashed. Or it gave an address Kiln never connects to, such as a private one. | [The node's lookup](#check-that-each-node-can-look-up-its-provider) |
| `no_socket` | The node had no file descriptor, port, address or memory left to connect to the provider, or no file descriptor or memory left to read the secret's file. | The open-file limit, the Erlang VM's port limit, and free memory and network ports. On IPv6, see [below](#check-that-each-node-can-look-up-its-provider). |

A lookup can't tell a problem with this server's DNS from one with the
provider's. So a failed lookup is never counted as the provider being down,
even when the provider's own DNS is what failed.

What happens to the attempt:

- **Sign-in and registration** are refused with "The human-verification check
  is unavailable right now. Try again in a moment." The password isn't checked,
  and the account's sign-in budget isn't used. It doesn't matter how many
  failed sign-ins the IP address has. `POST /api/auth/sign_in`, where it is
  challenged, answers `503` `challenge_unavailable`.
- **If that node's `outage_window` was already open** when the check began, the
  attempt gets the same treatment as one with no token, within the same limits
  (see [When the provider is down](#when-the-provider-is-down)).
- **If the check was asked for only by crowd pressure** (the client's network,
  or the [installation](#installation-wide-pressure)), with the email
  address's and the client address's own counts still under their
  thresholds, the sign-in is let through as during an outage, up to
  `ip_closed_after` failed sign-ins from that client address and within the
  account's budget. Refusing it would let anyone who keeps the installation
  under pressure turn a busy node into a refusal of every sign-in. The
  decision is then `fail_open` or `fail_closed`, not `overloaded`.
- **An attempt with no token**, when it's the
  [probe](#when-nothing-has-seen-the-provider-fail-yet) that this server could
  not run, is refused with "Complete the human-verification check below, then
  sign in again." (or "then register again.")
- **A form submission** is held, as when the provider could not be asked.

A pass or a refusal from the provider always counts, even if the check had to
wait for it. A `5xx` or `429` answer, a refused connection or a request that
times out on its own still counts as the provider being down, once every
request the check made had its slot and its address and none was short of a
socket.

A check waits for an outbound request slot for at most a third of its
`deadline`, and never more than 500 ms. With the default 3-second `deadline`
that is 500 ms. The limit is counted from when the check starts and covers all
the requests it makes, so a check that gets its slot still has time to use it.

The log says why, at most once a minute per node, starting "Human verification
could not run on this node". To count these checks, see
[Observability](observability.md#human-verification).

### Check that each node can look up its provider

Run these steps on every node: before you turn human verification on, before
you upgrade to a release with this behavior, and whenever the log says
`lookup_unavailable`. You need a shell on each node, or in each container,
while Kiln is running there. The command works on 1.9.0 and later. It runs the
lookup Kiln makes inside the running Kiln, so it uses the settings that Kiln
uses. It sends nothing to the provider. A lookup made on the container's host
can use other settings, so it doesn't show the same thing.

1. Look up the provider's host. For Turnstile:

   ```sh
   /app/bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.SafeUrl.resolve_pinned("https://challenges.cloudflare.com"))'
   ```

   For reCAPTCHA, use `https://www.recaptcha.net`. For a plugin's provider, use
   each host it sends its requests to. `/app` is where the official image keeps
   the release; elsewhere, use your own release's `bin/kiln_cms`.
2. Read the answer:

   | Answer | Meaning |
   |---|---|
   | `{:ok, {…}}` with four numbers | The lookup worked, and Kiln connects to that IPv4 address. |
   | `{:ok, {…}}` with eight numbers | The lookup worked, and Kiln connects to that IPv6 address, so the node needs a working IPv6 network. |
   | `{:error, "hostname could not be resolved"}` | The lookup failed. Check the container's or the node's DNS settings, and that its DNS servers answer for this host. |
   | `{:error, "hostname resolution timed out"}` | The lookup took too long. Kiln waits at most 3 seconds. |
   | `{:error, "must not resolve to a private or link-local address"}` | At least one address it gave is one Kiln never connects to. A DNS filter or an internal DNS zone can cause this. |

3. If any node gives an error, fix its DNS before you turn human verification
   on or upgrade.

This checks only the lookup, and only at that moment. It doesn't check that the
node can connect to the provider.

**IPv6.** When the address is an IPv6 one and the node has no usable IPv6
source address, the operating system can fail the connection with
`:eaddrnotavail`. Kiln reports that as `no_socket`, and the attempt is treated
the same way. This is how operating systems behave in general; it wasn't
reproduced with Kiln. Give the node a working IPv6 network, or have it look up
IPv4 addresses instead.

**In an emergency**, set `KILN_CHALLENGE_DISABLED=1` on every node and restart.
That turns human verification off on the whole deployment, forms included, so
turn it back on once the node is fixed. Passkeys, sign-in links and single
sign-on never ask for a check, but don't rely on them here: whatever stops the
check can stop them too.

### Certificates are loaded at boot

When `CHALLENGE_PROVIDER` is set and the kill switch is off, Kiln loads the
server's CA certificates as it starts, so a check doesn't have to load them
later, when the node may have nothing left to read them with. Boot waits for
them for up to 2 seconds. If they can't be loaded, or are still loading then,
Kiln logs a warning and starts anyway. The warning starts "Human verification is
configured, but this server's CA certificates could not be loaded at boot" or
"... were still loading after the time boot waits for them". Each check then
tries again until they have loaded. A check that can't load them still counts
as the provider being down, whatever the cause, so check that the server has a
CA bundle, and its open-file limit.

With `CHALLENGE_PROVIDER` unset, nothing is loaded at boot, even when a site
has [its own keys](#a-sites-own-keys). The first check with a site's keys then
loads them. If it can't, the entry is held.

### What still counts as the provider being down

Kiln can't recognize every problem on its own side. These still count as the
provider being down, so they can let attempts through within the limits and
start the `outage_window`:

- the node can't reach the provider's network, or isn't allowed to connect to
  it, except for the IPv6 case above;
- a check crashes, with none of the reasons above, or can't load the CA
  certificates, or Kiln's own check of the hostname crashes after a pass (a
  probe that crashes is different: it never starts the window);
- the secret can't be read for another reason: a missing file, or one Kiln may
  not read;
- a check runs out of time on this node after a quick lookup, before it waits
  for a slot or sends its request;
- with a plugin's provider, a check runs out of time before it looks up a host.

Two kinds of connection can also look the address up a second time, and Kiln
doesn't count that lookup: one to an IPv6 address, and one made with Erlang's
`socket` backend.

So when the `fail_open` count rises, check this server as well as the provider.

## Privacy

When the widget is shown, the visitor's browser loads a script and an iframe
from the provider, which sees their IP address and browser details:
`https://challenges.cloudflare.com` for Turnstile, `https://www.recaptcha.net`
and `https://www.gstatic.com` (Google) for reCAPTCHA. The script is loaded
only when the widget is actually on screen: a visitor who never crosses a
threshold never contacts the provider. With registration set to `always`,
every visitor who opens the registration form does.

Kiln's server sends the provider the secret key and the token, and the
visitor's IP address only if you set `send_remote_ip: true`.

The outage probe (see
[When nothing has seen the provider fail yet](#when-nothing-has-seen-the-provider-fail-yet))
sends only the secret key and the fixed token `kiln-outage-probe`: never the
visitor's IP address, even with `send_remote_ip: true`, and nothing else about
the visitor or the attempt.

On a form that uses [the site's own keys](#a-sites-own-keys), the browser and
the server contact the provider that site chose, and the token goes to the
site's own account there. Whether the visitor's IP address is sent is still
`send_remote_ip`, the operator's setting.

Name the provider (Cloudflare or Google) as a processor in your privacy
policy, and check whether your cookie or consent notice needs to mention it.
The check is a security measure on a page the visitor asked for, but whether
that needs consent where you operate is a question for your own advice.

On a form that asks for a check, every visitor who scrolls to the form loads
the provider's script, not only the ones that look suspicious.

The [known-device cookie](#browsers-that-signed-in-before) is set only in
a browser that completed a sign-in, never for a visitor. Its name is
`__Host-kiln_known_device` where the deployment's cookies are `Secure`
(`kiln_known_device` in development over plain HTTP). It is `HttpOnly`,
`SameSite=Lax`, `Path=/`, has no `Domain`, so it goes back only to the host
that set it, and lasts 90 days. It holds up to three entries, each an
account's id, a SHA-256 digest of its email address, the site's id, a stamp
derived from the account's credentials and the time it was issued. The
whole value is encrypted (AES-GCM, under a key derived from
`SECRET_KEY_BASE`), so neither its holder nor anyone else can read it, and
nothing about it is stored on the server. Kiln reads it only on the sign-in
pages, to decide whether to ask for the check. Because the sign-in page
passes it to its LiveView in the page itself, still encrypted, the sign-in
pages are sent with `Cache-Control: private, no-store`. It is not deleted at
sign-out. If your cookie notice lists cookies by name, add it: it is
security state for a sign-in the person made.

Tokens are never logged: `challenge_token`, `cf-turnstile-response`,
`g-recaptcha-response` and a form's `_kiln_challenge` are filtered from
request logs and scrubbed from error reports.

An installed plugin's provider may post its token under a field of its own
(`response_field`), whether or not it is the one in use. Kiln keeps that
field out of request logs and error reports by itself (#2508): its own
filter list is `config :kiln_cms, :filter_parameters`, and at boot, once the
plugins are loaded, Kiln adds every provider's field to it and hands the
result to Phoenix. To filter more fields of your own, set that key in your
overlay's `config/project.exs`. A config list there replaces the core's
rather than adding to it, so copy the whole list from `config/config.exs`
and append to it:

```elixir
config :kiln_cms, :filter_parameters, [
  # ...every entry from the core's config/config.exs...
  "my-own-secret-field"
]
```

An overlay that sets `config :phoenix, :filter_parameters` itself replaces
Kiln's filter outright, and Kiln adds nothing to it. Kiln then warns at boot
about a provider field it misses: "A human-verification provider posts its
token as my-captcha-response, which the request log does not filter: add it
to config :phoenix, :filter_parameters." It warns the same way about an entry
of Kiln's own list that yours misses, such as `email`. Add them to that
list, or move the list to `config :kiln_cms, :filter_parameters`.

## For API clients

`POST /api/auth/sign_in` is **unchanged** unless the operator sets
`CHALLENGE_API_SIGN_IN=true`. With it off, the endpoint is never challenged,
whatever its counters say. Turn it on only when every client that signs in
through the API can draw the provider's widget and send its token. A
server-side integration should use an API key instead.

**The default will change.** A later release will challenge this endpoint by
default whenever a usable provider is configured. An unset value
changing meaning waits for a major release ([overlay
contract](overlay-contract.md), [API guide](api.md#human-verification)):
that is 2.0.0, and not before 2027-06-17. Until then, a deployment with a usable
provider that has not set `CHALLENGE_API_SIGN_IN` logs one warning at boot,
and the **Human verification** check on **Security posture** says
**Review**: "Sign-ins through the API aren't asked to prove they're human,
because CHALLENGE_API_SIGN_IN isn't set. A later release will ask them by
default: set it to true to ask them now, or to false to keep today's
behaviour." Choose now: `true` to be challenged from today, `false` to keep
today's behaviour after the default changes. A value Kiln cannot read as on
or off is ignored with a boot warning, and the posture check names it.

With it on, the endpoint is asked for the check when:

- **the email address has had 3 attempts from this client** (the IPv4
  address, or the IPv6 `/64`) in the account's 15-minute window. Attempts
  from other clients don't count here, so failures elsewhere don't make an
  app that signs its users in from its own servers draw a widget. A
  sign-in that completes from a client clears that client's count;
- **or the email address has had 10 attempts in all**, from every client and
  both doors together (`api_account_ceiling`). This keeps a run of guesses
  spread over many clients from using up the account's sign-in budget of 20
  without ever meeting a check, which would pause the account;
- **or this client has had 5 failed sign-ins** in 15 minutes, as on
  `/sign-in`;
- **or, for an IPv6 client only, its `/56` has failed sign-ins on 10
  different email addresses** that none of them has resolved
  ([Failed sign-ins across many accounts](#failed-sign-ins-across-many-accounts)).
  An IPv4 client is never asked for its network, because a `/24` is often
  shared (a cloud provider's range, a carrier-grade NAT) and a neighbour's
  failures would otherwise make every app in it draw a widget.

Installation-wide pressure never applies to this endpoint: a headless client
usually cannot draw the widget, and anyone who keeps the installation's
failures up could otherwise make every app that signs people in through the
API ask. The known-device cookie doesn't apply either; the API never sets or
reads it.

With it on, a sign-in that needs a check answers `401`:

```json
{
  "errors": [
    {
      "status": "401",
      "code": "challenge_required",
      "detail": "Complete a human-verification challenge.",
      "meta": {
        "provider": "turnstile",
        "site_key": "0x4AAAAAAA...",
        "script_url": "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit",
        "global": "turnstile",
        "onload_param": null,
        "render_options": {"response-field": false},
        "action": "sign_in",
        "action_option": "action",
        "interactive": false,
        "api": "explicit_render"
      }
    }
  ]
}
```

`meta` describes the widget whichever provider the operator chose, so a
client can draw any of them with the same code (see
[Draw the widget in your own front end](api.md#draw-the-widget-in-your-own-front-end)). Draw it,
then send the same request again with the token:

```sh
curl -s -X POST https://cms.example.com/api/auth/sign_in \
  -H 'content-type: application/json' \
  -d '{"email": "editor@example.com", "password": "…", "challenge_token": "<token>"}'
```

The widget must be drawn on a host the deployment serves (or one listed in
`CHALLENGE_HOSTNAMES`), or Kiln refuses the token. A native app that draws the
widget in a web view needs that view's host added to the provider's key (the
Turnstile widget's hostnames, or the reCAPTCHA key's domains) and to
`CHALLENGE_HOSTNAMES`.

The other answers are `401` `challenge_failed` (the token was refused; same
`meta`) and `503` `challenge_unavailable` with `retry-after: 30` (the provider
is down and the IP address is past `ip_closed_after`, or the server could not
run the check). A sign-in asked for the check only because of its IPv6
network, when the server could not run it, is let through as during an
outage instead, up to `ip_closed_after`. See
[the API guide](api.md#human-verification).

## Public forms

A site admin can make a public form ask every visitor for a check before the
submission is acted on. It is set **per form** and is **off** by default. It
needs a provider: the operator's (see
[Turn on human verification](#turn-on-human-verification)) or
[the site's own](#a-sites-own-keys). Sign-in and registration do not have to
be on for it.

Unlike sign-in, the check on a form never turns a visitor away for want of
a token. A submission without a passing check is **held**: it is stored in
**Spam** for an admin to review, and nothing is done with it. The visitor
gets the form's usual success message or redirect either way. So a real
visitor whose
widget could not load still reaches the inbox, and a script that never ran
the widget gets nothing mailed, forwarded or counted. See
[ADR 0021](decisions/0021-a-form-opts-in-to-human-verification-and-an-unverified-submission-is-held-not-refused.md).

The one exception is a submission that carries a file (#2263): it is
refused unless the check was passed, and a form that is not held to a check
takes no file at all. See
[Submissions with a file](#submissions-with-a-file).

### Ask for a check on a form

You need the **admin** role: the Forms pages are admin-only.

1. Open **Forms** (`/editor/forms`) and click the form's name. The builder
   opens on its **Fields** tab.
2. Click the **General** tab.
3. Tick **Ask visitors to complete a human-verification check**. The line
   under it explains what happens to submissions without a check, and its
   **Learn more** link opens this section. When the provider makes visitors
   interact (reCAPTCHA's checkbox, or a plugin's provider that says it is
   interactive), the line adds "Visitors will tick a checkbox before sending.
   Without it, submissions are held in Spam for review."

   If the box is greyed out, no form on this site can ask yet, and the line
   under it says why:

   | The line reads | Why, and what to do |
   |---|---|
   | "No human-verification provider is set up. A site admin can add this site's own keys, or the operator can set one up for every site." | The operator has no working provider, site key and secret, and this site has no keys. Add [the site's own](#a-sites-own-keys), or ask the operator. |
   | "Human verification is turned off for every form on this site." | A site admin turned it off for the whole site ([Turn it off for the whole site](#turn-it-off-for-the-whole-site)). |
   | "This site's human-verification settings can't be used right now." | See [When a site's settings can't be used](#when-the-settings-cannot-be-used). |
   | "Human verification isn't available on this deployment. Ask the operator to configure it." | The operator set `CHALLENGE_FORMS=false` or has the kill switch on. |

   The first three have a **Human verification settings** link to the site's
   settings page. The builder checks again each time you click **Save**, so
   once the cause is fixed, a save brings the box back.
4. Click **Save**. The builder says **Saved.**
5. Open the form in a private browser window, at `/forms/<slug>` on the
   site's host or on a published page that has the form block. Above the
   submit button, a status line reads "Loading the human-verification
   check…", then the widget appears, and "Check complete." once it is solved
   (Turnstile often solves it without a click; with reCAPTCHA, tick the box).
6. Send the form. Back in the builder, open the **Entries** tab: the new
   entry carries a **Verified** badge.

To switch it off, untick the box on the **General** tab and click **Save**.
That works even while verification is unavailable on the deployment, so a
form is never stuck asking.

The widget is drawn wherever the form is: on a delivered page (inside a
columns block or an experiment variant too), on the form's own page
`/forms/<slug>`, and inside the embed iframe (`embed.js`). An embedded form
needs no extra host configuration: the iframe is served from the site's own
host. Previews render no form, and fired artifacts keep their
`data-kiln-form` placeholder, so neither changes.

### What visitors see

The widget sits above the submit button with a status line under it, the
same lines as on sign-in: "Loading the human-verification check…", "Check
complete.", "The check expired. Complete it again." What happens when the
visitor clicks submit before the check has finished depends on the widget:

- **A check that finishes on its own** (Turnstile): the line reads
  "Finishing the human-verification check…" and the form waits up to 8
  seconds for it, then sends anyway.
- **A check the visitor has to complete** (reCAPTCHA's checkbox, or a
  plugin's provider that says it is interactive): the first click does not
  send. The line reads "Complete the check above, then send again." A second
  click sends the form as it is, and a submission without a token is held
  for review like any other.

If the widget cannot load (a script blocker, a network that blocks the
provider), the line reads "The human-verification check
could not load." and under it: "If the check doesn't load, you can still
send this form — it will be reviewed before it's acted on." When it was the
provider's script that never loaded, a third line names the hosts to allow:
"If you use a content blocker, allow challenges.cloudflare.com." (reCAPTCHA
names its two hosts). An error from the widget itself shows the first two
lines only. Without JavaScript the form shows "This check needs JavaScript."
and the same sentence.

The provider's script loads only when the widget scrolls into view, so a
visitor who never reaches the form never contacts the provider.

### What happens to each submission

The check runs only after the form's own fields are valid, so a visitor who
mistyped an email address keeps their token for the next try. A submission
that trips the honeypot is discarded before the check, as before.

| The check | What happens | Badge on the **Entries** tab |
|---|---|---|
| Passed | Accepted as usual: notification email, autoresponder, `form.submitted` webhook, experiment conversion | **Verified** |
| No token: the widget did not load, JavaScript was off, or a script never ran it | **Held**: stored in **Spam**; the visitor sees the success message | **Held** ("Held: sent without completing the check.") |
| Solved on a host the form doesn't accept: one this deployment does not serve or, with [the site's own keys](#which-hostnames-count), one the site does not | **Held**, and the log names the host (see [Headless sites](#headless-sites)) | **Held** ("Held: the check was completed on a hostname this form doesn't accept.") |
| It couldn't be verified: a timeout, a network error, a `5xx` or `429`, a check [this server could not run](#when-this-server-cannot-run-the-check), or a site's own settings that [can't be used](#when-the-settings-cannot-be-used) | **Held** | **Held** ("Held: the check couldn't be verified.") |
| Refused: wrong, expired, already used, malformed, or drawn for another action | **Not stored.** The form comes back (`422`) with the visitor's values and a fresh widget, and "The human-verification check didn't pass. Complete it again, then send the form." | — |

A held submission is never mailed to `notify_email`, never autoresponded
to, never sent to webhooks and never counted as an experiment conversion.
Hover a badge to see its reason.

There is no grace period when you switch the check on: a visitor who loaded
the page before, in a tab left open or from a cache (a delivered page may be
served for up to six minutes), sends without a token and lands in Spam.

### Submissions with a file

A form with a **File upload** field
([Take a file on a form](forms.md#take-a-file-on-a-form)) treats a
submission that carries a file more strictly. Scanning and storing a file
costs the server far more than storing text, and a held submission keeps
its data for as long as Spam is kept, so a file is taken only from a
visitor who passed the check:

| The check, on a submission with a file | What happens |
|---|---|
| Passed | Accepted as usual, and the file is scanned and stored |
| No token, or solved on a host the form doesn't accept | **Not stored.** The form comes back (`422`) with "The human-verification check didn't pass. Complete it again, then send the form." |
| It couldn't be verified (the provider could not be asked, or this server could not run the check) | **Not stored.** The form comes back with "This couldn't be checked right now. Try again in a few minutes." |
| Refused | **Not stored**, as for any submission |

The file is never read in the last three cases. A submission to the same
form **without** a file (an optional file field left empty) is held as in
the table above.

A form with a file field that is not held to a check takes no files at
all. That is a form whose box is not ticked, and also one that asks for a
check no visitor can complete right now: the operator turned forms' checks
off, a site admin [turned it off for the site](#turn-it-off-for-the-whole-site),
no provider is set up, or the site's own settings leave no widget to draw
(the last two rows of
[When the settings cannot be used](#when-the-settings-cannot-be-used)). An
optional file field
is then not shown, a file sent for it anyway is refused without being read,
and a form with a required file field is closed
([When the site cannot take files](forms.md#when-the-site-cannot-take-files)).
The form still saves. The builder says on the file field: "File uploads are
off: file uploads need a human check on this form." Kiln asks again when a
page is drawn and when a submission arrives, so files come back as soon as
the form is held to a check, with nothing to save again.

The [file limits](forms.md#file-limits), the two byte budgets included,
apply on top of the check: only a submission that passed it is counted.

### Review held submissions

1. Open the form's **Entries** tab and click **Spam**. Held entries carry a
   **Held** badge. On a form that asks for a check, the **Learn more** link
   beside the filters opens this section.
2. Read the entry. If it is genuine, click **Mark as reviewed** on it (or
   tick several and use **Mark as reviewed** in the bar above the list).

Marking an entry reviewed does not send its notification or webhook after
the fact: that only ever happens when the submission arrives. Act on it by
hand. Spam, held entries included, is deleted after `spam_retention_days`
(30 days by default), so review it before then.

When Spam holds entries whose check was solved on a host the form doesn't
accept, the **Entries** tab says so above the list, whatever filter
is selected: "2 entries in Spam were held because their human-verification
check was completed on a hostname this form doesn't accept. If a headless
site sends this form, ask the operator to add its hostname to
CHALLENGE_HOSTNAMES. Held entries are deleted with the rest of Spam, so
review them before then." Past 1,000 such entries it says "More than 1,000
entries" instead of the count. This is how a headless front end missing from
`CHALLENGE_HOSTNAMES` shows up: every submission it sends is held for that
reason (see [Headless sites](#headless-sites)). The notice goes once those
entries are reviewed or deleted.

A red notice on the same tab, "This site's human-verification settings can't
be used, so every entry to this form is held in Spam, even when the visitor
completed the check.", means the site's own settings need a site admin: see
[When a site's settings can't be used](#when-the-settings-cannot-be-used). The
site's admins also get
[an alert](#get-your-forms-working-again-after-the-alert), once for the site.

The first time a form holds an entry whose check was solved on a host it
doesn't accept, Kiln also records a
`form_entry_held_wrong_host` [security event](security-events.md) and raises
the site's `form_held_wrong_host` [security alert](security-alerts.md): the
bell and an email to the site's admins, and any webhook subscribed to
`security.form_held_wrong_host`. The email names the form and the fix: add
the front end's hostname to `CHALLENGE_HOSTNAMES`, or, if no site of yours
sends the form, someone may be posting to it from a site of their own. It
happens once per form, not per entry; the Entries notice keeps the count.
Like every alert it is sent at most once per site every 15 minutes: another
form's first hold in that time is only counted in the window's summary, so
read the security log (type **Form entry held: verified on another host**)
for every form it happened on. A form held while the alert was off does not
alert when you turn it back on.
The event records the form only, never the visitor's address, the entry or
the host the provider reported. Turn the alert off under **Security alerts**
(**Form entries held for another host**).

**Export CSV** on the same tab carries each entry's outcome in its last
column, `challenge`: `passed`, `missing`, `wrong_host` or `unavailable`, the
same as the badge, so you can sort a large Spam export by reason. See
[Read entries after a rename](forms.md#read-entries-after-a-rename).

### Headless sites

A front end that renders a form from `GET /api/forms/<slug>` has to draw the
widget itself. Without a token, everything it sends is held.

1. Add the front end's hostnames to the provider's key (the Turnstile
   widget's hostnames in Cloudflare, or the reCAPTCHA key's domains). With
   [the site's own keys](#a-sites-own-keys) a site admin does this at the
   site's own provider account; otherwise ask the operator.
2. Ask the operator to add the same hostnames to `CHALLENGE_HOSTNAMES` (see
   [Turn on human verification](#turn-on-human-verification)), whoever's keys
   the form uses. Kiln accepts a token only when the provider reports a host
   this deployment serves (with the site's own keys, a host of this site) or
   one listed there.
3. Read the form's schema. Its `challenge` is `null` for a form that does not
   ask, or this:

   ```sh
   curl -s https://cms.example.com/api/forms/contact
   ```

   ```json
   {
     "slug": "contact",
     "name": "Contact",
     "honeypot_field": "website",
     "submit_url": "/forms/contact",
     "challenge": {
       "required": true,
       "provider": "turnstile",
       "site_key": "0x4AAAAAAA...",
       "script_url": "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit",
       "global": "turnstile",
       "onload_param": null,
       "render_options": {"response-field": false},
       "action": "form",
       "action_option": "action",
       "interactive": false,
       "api": "explicit_render",
       "field": "_kiln_challenge",
       "without_token": "held"
     },
     "fields": ["…"]
   }
   ```

4. Load `script_url` and render the widget as
   [Draw the widget in your own front end](api.md#draw-the-widget-in-your-own-front-end) describes.
   With Turnstile that is `turnstile.render(element, {"response-field": false,
   sitekey, action: "form", callback})`; Kiln refuses a Turnstile token drawn
   for another action. With reCAPTCHA, `action_option` is `null`: pass no
   action, and wait for the `onload` callback before rendering.
5. Send the token as a string under `field`, beside the form's values, in
   the request body (a token in the query string is not read):

   ```sh
   curl -s -X POST https://cms.example.com/api/forms/contact \
     -H 'content-type: application/json' \
     -d '{"email": "visitor@example.com", "message": "Hello", "_kiln_challenge": "<token>"}'
   ```

   ```json
   {"ok": true, "message": "Thanks, we'll be in touch.", "challenge": "verified"}
   ```

   When `_kiln_challenge` is absent or empty, Kiln reads the field the
   provider's own markup posts instead: `g-recaptcha-response` with
   reCAPTCHA (its widget adds that field inside the form), or a plugin
   provider's own field. `cf-turnstile-response` is accepted last, whatever
   the provider.

`challenge` in the answer is `"verified"`, or `"held"` when the submission
was kept for review. When a site's own settings
[can't be used](#when-the-settings-cannot-be-used), `challenge` in the schema
can be `null` while every submission to the form still answers `"held"`. A
refused token is a `422`:

```json
{
  "ok": false,
  "errors": {"_kiln_challenge": "did not pass the human-verification check"},
  "challenge": "failed"
}
```

Draw a fresh widget and send again: a token is good for one request. A form
that does not ask answers exactly as it did before, with no `challenge`
key. Full reference: [the API guide](api.md#human-verification-on-forms).

A submission that trips the honeypot is not checked and gets the same
answer, `"verified"` with any token and `"held"` without one, except where a
real submission would get the `422`: a bot that sends a junk token can tell
the two apart. The [threat model](threat-model.md) keeps this as a known
residual.

#### A server that relays submissions

If your front end's server posts submissions to Kiln for the browser, Kiln
sees the server's address, not the visitor's. Every relayed submission then
shares one per-address `:form` rate-limit bucket, and with `send_remote_ip`
on, the provider is sent the server's address for every visitor.

To pass the visitor's address on:

1. The relay adds the address its own visitor connected from to
   `X-Forwarded-For` on each request it sends Kiln. It takes that address
   from the connection, never from a header the browser sent.
2. The operator sets `TRUSTED_PROXIES` to comma-separated CIDRs that cover
   the relay's address, and every proxy in front of Kiln (see
   [`TRUSTED_PROXIES`](environment-variables.md#server-and-networking)).
   Kiln reads `X-Forwarded-For` from the right and takes the first address
   that is not a listed proxy. Every relay and proxy must be listed, private
   addresses included, or Kiln takes its address for the visitor's.

With `TRUSTED_PROXIES` unset, Kiln ignores `X-Forwarded-For`, so every
relayed submission carries the relay's address. On a platform where
`CLIENT_IP_HEADER` is honoured (Fly.io, Railway, DigitalOcean App Platform),
the platform's own header wins, and it names the relay.

### Turn forms off for the whole deployment

The operator can stop every form asking without touching any form's
setting:

```sh
CHALLENGE_FORMS=false
```

Restart every node. Every form then renders and submits as if its check
were off, and the **General** tab greys the box out for forms that do not
have it on. Each form's setting is kept, so unsetting the variable and
restarting puts them back. It covers forms that use
[a site's own keys](#a-sites-own-keys) too, and `KILN_CHALLENGE_DISABLED=1`
has the same effect on forms. An operator's provider that is not fully
configured has it only on sites without keys of their own.

**Forms with a file field take no files meanwhile** (#2263): a file is read
only after a passed check, and there is none to pass. Their optional file
fields are not shown, and a form with a required file field is closed with
"This form can't take files right now, so it is closed. Try again later."
Before you set the variable, open **Security posture**:
[File uploads on forms](security-posture.md#file-uploads-on-forms) is
**Not applicable** when no form has a file field. See
[When the site cannot take files](forms.md#when-the-site-cannot-take-files).

### What can go wrong with forms

| You see | Meaning |
|---|---|
| The **General** tab's box is greyed out | The line under it says why: see step 3 of [Ask for a check on a form](#ask-for-a-check-on-a-form). |
| Saving is refused with "can't be turned on: human verification isn't available for this site's forms. A site admin can set it up on the Human verification page, unless the operator has turned it off." | What the form would have used went away between loading the tab and saving: the operator's provider, the site's own settings, or the operator's permission. Reload the page and read the line under the box. |
| Every entry from a headless site is **Held**, and the log says "A form submission's human-verification token was solved on "www.example.org", which this deployment does not serve; it was held as spam. If that is your own site, add it to CHALLENGE_HOSTNAMES." | That host is not in `CHALLENGE_HOSTNAMES`. Logged at most once a minute per node. With the site's own keys the line starts "Human verification for site" and the site's id instead, and says the host "is not one of the site's hosts": see [Which hostnames count](#which-hostnames-count). |
| Every entry from a headless site is **Held** as "sent without completing the check", and nothing is logged | The front end is not sending `_kiln_challenge` (or the provider's own field, such as `g-recaptcha-response`). |
| Entries are **Held** as "the check couldn't be verified" | Kiln could not reach the provider or read its own secret key, [this server could not run the check](#when-this-server-cannot-run-the-check), or the site's own settings [can't be used](#when-the-settings-cannot-be-used). The badge is the same for all four. A site admin can open **Human verification** (`/editor/human-verification`) to check the last. Otherwise check `kiln_cms.challenge.verify.stop.count` with `action="form"` by `result` ([Observability](observability.md#human-verification)). |
| With reCAPTCHA, every visitor who ticked the box gets the form back with "The human-verification check didn't pass. Complete it again, then send the form." | Most likely a wrong secret key (`CHALLENGE_SECRET_KEY`, or the site's own on **Human verification**): Google answers it as if the token were bad, so nothing can pass. See the reCAPTCHA rows in [What can go wrong](#what-can-go-wrong). |
| A visitor's first click on the submit button does nothing but show "Complete the check above, then send again." | Expected with an interactive check such as reCAPTCHA's checkbox. A second click sends, and the submission is held for review if the check was not completed. |
| An embedded form draws no widget, and its entries are all **Held** | The embed's script `/assets/js/challenge_static.js` is missing: a custom asset build that skipped the `kiln_challenge_embed` esbuild profile. |
| A form on a delivered page or at `/forms/<slug>` draws no widget, and its entries are all **Held** | The page's script did not run. Those pages load `/assets/js/public.js`, which mounts the widget, or `/assets/js/app.js` when `public.js` was not built (see [Which script a page loads](frontend-assets.md#which-script-a-page-loads)). Look in the browser's network tab for which one the page asked for and whether it loaded. A release that gained `public.js` after boot keeps serving `app.js` until it restarts, which still mounts the widget. |
| A burst of **Held** entries right after switching the check on | Pages loaded (or cached) before the switch; see above. |
| A form's file field is gone from the page, or a form that requires a file reads "This form can't take files right now, so it is closed. Try again later." | The form is not held to a check a visitor can complete, so it takes no files. Open the form in the builder: the file field says why. See [Submissions with a file](#submissions-with-a-file). |
| A visitor who attached a file gets the form back with "The human-verification check didn't pass…" or "This couldn't be checked right now…", where the same form without a file would have been accepted and held | Expected: a file is taken only with a passed check. See [Submissions with a file](#submissions-with-a-file). |

<a id="a-sites-own-keys"></a>

## A site's own keys

A site admin can have their site's public forms use the site's own account at
a provider instead of the operator's (#2505), or turn the check off for every
form on the site. This is for **forms only**. Sign-in and registration on
every site keep the operator's provider and keys, because an account signs in
on every site it belongs to.

What a form uses is decided in this order:

1. The operator turned the check off for forms (`CHALLENGE_FORMS=false`, or
   the kill switch): no form asks, whatever the site saved.
2. The site turned it off: no form on the site asks.
3. The site has its own keys: those, and nothing of the operator's. The
   operator doesn't need a provider.
4. Otherwise: the operator's, as before.

Each form still decides for itself, on its **General** tab, whether it asks.

### Set up keys for your site

You need the **admin** role on the site.

1. Open **Configure → Integrations → Human verification**
   (`/editor/human-verification`). **In use now** says whose keys the site's
   forms use at the moment.
2. Under **Provider**, choose one. Cloudflare Turnstile and Google reCAPTCHA v2
   are always offered, and so is a plugin's provider while the operator has it
   named in `CHALLENGE_PROVIDER`. Two fields appear, **Site key** and **Secret
   key**. Once you save, the provider's script runs on the pages that show a
   form that asks.
3. In your own account at the provider, create the key (a Turnstile widget, or
   a reCAPTCHA key of type **reCAPTCHA v2**, **"I'm not a robot" Checkbox**)
   and add every hostname your forms are on: your custom domain, your
   subdomain, and any headless front end. A hostname missing there makes the
   widget fail to load on it.
4. Paste the **Site key** and the **Secret key**. The site key is public: it
   is on every page with a form. The secret key is stored encrypted and never
   shown again.
5. Click **Save**. The page says **Human verification saved.**, **In use now**
   reads "This site's own ... keys", and **Accepted hostnames** lists the
   site's hosts. Check that each one your forms are on is at the provider too.
6. Click **Test the saved keys** and read the answer
   ([What the test tells you](#what-the-test-tells-you)).
7. Turn the check on for a form: tick **Ask visitors to complete a
   human-verification check** on its **General** tab and click **Save**
   ([Ask for a check on a form](#ask-for-a-check-on-a-form)).
8. Open the form in a private browser window, complete the check and send a
   real entry. On the form's **Entries** tab it carries a **Verified** badge.
   This is the only step that tests the site key, the hostnames and, with
   Google, the secret key.

After a change, pages that visitors already have open, or that a cache holds
(for up to six minutes), keep the old check. A form sent from one usually comes
back with a fresh widget and "The human-verification check didn't pass.
Complete it again, then send the form."

To replace the secret key, type the new one and click **Save**. Leave the
field blank to keep the saved one, also when only the site key changes. When
you choose another provider, enter its secret key too: the saved one belongs to
the old provider and is never sent to the new one.

### What the test tells you

**Test the saved keys** asks the provider about a token that cannot be genuine,
using the secret key the site has saved, and changes nothing. It never tests
the site key. The button is there while a built-in provider's keys are saved
and the operator allows the check on forms. It isn't offered for a plugin's
provider, because Kiln never calls a plugin for a token nobody submitted.

| The page says | Meaning |
|---|---|
| "The provider accepted the secret key. The site key isn't part of this test." | The secret key works. |
| "Google answered, but it doesn't say whether a secret key is wrong. Send one of your forms to be sure." | Google was reached. It answers a wrong secret key the way it answers a bad token, so only a real entry shows whether the key is right. |
| "The provider refused the secret key. Check it and enter it again." | The secret key is wrong, or was replaced at the provider. |
| "There was no usable answer from the provider, so this says nothing about the keys. Try again in a moment." | The provider was down, this server couldn't ask it, or something in between answered. |
| "The saved secret key can't be read. Re-enter it." | The secret key can't be decrypted ([When a site's settings can't be used](#when-the-settings-cannot-be-used)). |
| "This site's settings couldn't be read just now. Try again in a moment." | The database couldn't be read, which says nothing about the keys. |
| "Too many tests. Wait a minute and try again." | A site gets six tests a minute (on each server node). |

### Which hostnames count

With the site's own keys, a completed check counts only if the provider says it
was completed on:

- one of **this site's** hosts: its custom domain, its subdomain and its
  console host (for the default site, also the deployment's main host and
  console host). The page lists them under **Accepted hostnames**;
- or a host the operator listed in `CHALLENGE_HOSTNAMES`. The page says there
  may be some and doesn't name them, because they can belong to other sites.

Another site's host on the same deployment doesn't count. An entry whose check
was completed anywhere else is held. If a headless front end sends your forms,
ask the operator to add its hostname to `CHALLENGE_HOSTNAMES`: a site cannot
add one itself.

While the site's forms use the operator's keys, the rule is the deployment's,
as before: any host the deployment serves counts.

### Turn it off for the whole site

Set **Checks on this site's forms** to **No form on this site asks for a
check** and click **Save**. **In use now** reads "Off for every form on this
site". Each form's own setting and the site's keys are kept, so setting it back
to **Forms that ask for a check get one** restores everything.

To go back to the operator's configuration, click **Remove**. That deletes the
site's settings and its keys.

### When the settings cannot be used

If a site's own settings are saved but can't be used, its forms never quietly
stop asking, and never fall back to the operator's keys. What they are sent is
held in Spam for review. Spam is deleted after `spam_retention_days` (30 days
by default), so review it before then. The site's
[Security posture](security-posture.md#site-human-verification)
page lists the problem too.

| What happened | On the form | Entries | What to do |
|---|---|---|---|
| The saved secret key can't be decrypted. The page shows "The saved secret key can't be read. Re-enter it." Usually `SECRET_KEY_BASE` changed ([secrets-rotation.md](secrets-rotation.md)) | The widget is still drawn | Held, even when the visitor completed the check | Enter the secret key again and save |
| Turnstile refuses the secret key | The widget is still drawn | Held | Test the keys, then enter the right one |
| The provider is no longer available: a plugin's, when the operator no longer names it or removed the plugin. **In use now** says "Can't be used: the provider this site chose is no longer available." | No widget | Held, whatever was sent | Choose another provider and enter its keys, or click **Remove** |
| The settings can't be read, for example while the database is failing. **In use now** says "Can't be read right now." | No widget. The page is sent as `private, no-store`, so no shared cache keeps it | Held, whatever was sent | Usually nothing: the next page that can read them has its widget again |

In the last two rows, `challenge` in `GET /api/forms/<slug>` is `null`, because
there is no widget to describe, while the answer to a submission still says
`"challenge": "held"`. With no widget there is no check to pass, so in those
two rows the site's forms take no files either (#2263): see
[Submissions with a file](#submissions-with-a-file). In the first two rows the
widget is drawn and a file field with it, and every submission with a file is
refused, because none can pass.

A wrong reCAPTCHA secret key is different: Google answers it like a bad token,
so every visitor who completes the check gets the form back with "The
human-verification check didn't pass." and nothing is stored. Send a real entry
after every change to a reCAPTCHA key.

### Get your forms working again after the alert

When a submission runs into one of the first three rows above, Kiln sends the
site's admins a [security alert](security-alerts.md) by bell and email: "This
site's human-verification settings can't be used (noticed on form contact)".
The form named is only the one it was noticed on. Every form on the site that
asks for a check has the same problem.

You need the **admin** role on the site.

1. Read the email: it says which of the three it is. So does **Reason** on the
   **Human-verification settings can't be used** event in the
   [security log](security-events.md).

   | Reason | What to do |
   |---|---|
   | the saved secret key can't be read | Enter the secret key again. If the operator changed `SECRET_KEY_BASE`, they can recover the saved key instead: see [secrets-rotation.md](secrets-rotation.md) |
   | the provider refuses the secret key | Copy the secret key from your account at the provider and enter it again |
   | the provider is no longer available | Choose another provider and enter its keys, click **Remove** to use the operator's own, or ask the operator to bring the provider back |

2. Open **Human verification** (`/editor/human-verification`), make the change
   and click **Save**.
3. Click **Test the saved keys** if the button is there, then send a real
   entry from one of your forms. On its **Entries** tab it carries a
   **Verified** badge.
4. On each form that asks for a check, open **Entries**, click **Spam** and
   review what was held ([Review held submissions](#review-held-submissions)).
   Held entries are deleted with the rest of Spam. Submissions with a file
   were refused, not stored, so there is nothing to recover for those.

**You get it once.** Kiln records one event per site since the settings were
last saved, however many forms and entries are affected:

- **A save that changes something starts again.** If the settings still can't
  be used, the next submission records a new event. Within 15 minutes of the
  first it comes in the summary, like
  [any alert](security-alerts.md#one-alert-per-kind-every-15-minutes), whose
  email says the settings were saved again and still couldn't be used. So
  don't take silence for a fix: send a real entry. Clicking **Save** with
  nothing changed doesn't count.
- **It comes again as a reminder** if nothing was done by the time the
  security log's
  [retention](security-events.md#set-how-long-events-are-kept) deletes the
  event (365 days by default). Spam is usually deleted long before that.
- **A repair without a save doesn't start again.** If the operator puts the
  old `SECRET_KEY_BASE` back or runs `mix kiln.vault.reencrypt`, the keys
  work. If they later stop working, no second alert comes until the settings
  are saved with a change or the event is deleted.

The alert is on by default. Turn it off under **Security alerts** (**Human
verification can't be used**); a webhook gets it as
`security.form_check_unusable` once an admin ticks that event. An event
recorded while the alert was off does not alert when you turn it back on.

### What does not send the alert

The alert needs a submission: it is sent when someone sends a form that asks for
a check. [Security posture](security-posture.md#site-human-verification)
shows a missing provider or an unreadable secret key without one. An entry held in Spam raises it, and so does a refused
submission with a file, or one sent from the site or an embed to a form that is
closed because it requires a file and the provider is no longer available. A
submission that trips the honeypot raises nothing.

These raise nothing either:

- **A problem that passes by itself**: the provider is down,
  [this server could not run the check](#when-this-server-cannot-run-the-check),
  the settings couldn't be read, or the keys were changed while the check was
  running.
- **The operator's own keys.** A site's admins can't fix those.
- **A wrong reCAPTCHA secret key.** Google answers it like a bad token, so
  Kiln can't tell. Visitors get the form back, and nothing is held.
- **An entry sent without completing the check**, while the secret key can't
  be read or is refused. It is held as "sent without completing the check"
  before the key is used. When the provider is no longer available there is no
  widget to complete, so any entry raises the alert.

### What a save can refuse

| Message | Meaning |
|---|---|
| "is required for this provider" (**Site key** or **Secret key**) | A provider needs both keys. |
| "must be entered again when the provider changes" (**Secret key**) | Enter the new provider's secret key. |
| "must not be the secret key: the site key is shown to every visitor" (**Site key**) | The same value is in both fields. |
| "must be the key as the provider shows it, without spaces" (**Site key**) | The site key has a space or another character no key has. |
| "can't be set: the operator has turned human verification off for forms on this deployment" (**Provider**) | Only the operator can lift it. See [What an operator controls](#what-an-operator-controls). |
| "isn't a provider this deployment offers" (**Provider**) | A plugin's provider the operator no longer names. |

### What an operator controls

**A site can bring its own keys when you have no provider.** Since #2505, a
site admin on any deployment can add a provider's script (Cloudflare's,
Google's, or that of the plugin provider you name) to their own site's public
pages that show a form that asks. To rule that out, set `CHALLENGE_FORMS=false`
before you upgrade.

- **`CHALLENGE_FORMS=false` is a ceiling**, and so is the kill switch. No form
  asks, sites' saved keys go unused, and no site can add or change keys. A site
  admin can still turn the check off for their site or remove saved keys, and
  the page tells them why the fields are locked. Sites' settings are kept, so
  lifting it puts them back.
- **`CHALLENGE_HOSTNAMES`, `verify_hostname` and `send_remote_ip` stay yours**
  and apply to sites' keys as to your own. A site admin who needs a headless
  front end accepted has to ask you.
- **`CHALLENGE_PROVIDER` decides which plugin provider sites may pick.** Naming
  one offers it to every site, even if you set no keys for it. If you later
  name another or remove the plugin, the forms of every site that picked it
  hold their entries until a site admin changes it. The built-in providers are
  always offered.
- **Sign-in never depends on a site's keys.** A site's failing keys don't open
  the [outage window](#when-the-provider-is-down), and are counted apart from
  yours when Kiln looks for a wrong reCAPTCHA secret.
- **Allow the outbound calls.** Your servers call the provider each site picks:
  `challenges.cloudflare.com` for Turnstile, `www.recaptcha.net` for
  reCAPTCHA. [Check each node's lookup](#check-that-each-node-can-look-up-its-provider)
  for both.
- **The log names the site.** Problems with a site's keys start "Human
  verification for site" and the site's id, and never contain a key. Each kind
  is logged at most once a minute per site and node: the settings could not be
  read, the provider is no longer available, the secret key was refused or
  could not be read, a check was completed on another host. The line for a
  probably wrong reCAPTCHA secret comes at most once per 5-minute window, as
  for your own.
- **The site's admins are alerted**, not you, when the site's secret key can't
  be decrypted or is refused, or its provider is no longer available
  ([the alert](#get-your-forms-working-again-after-the-alert)). A site with no
  admins of its own sends its alerts to the platform admins. After a
  `SECRET_KEY_BASE` change that left keys unreadable, or after you remove a
  provider plugin, expect one from each affected site.
- **Metrics.** The `[:kiln_cms, :challenge, :verify, :stop]` event carries
  `source`: `:site` or `:operator` ([Observability](observability.md#human-verification)).

The secret key is encrypted under `SECRET_KEY_BASE`: include it when you
[rotate that](secrets-rotation.md). A [scrubbed staging copy](staging-environments.md)
has every site's settings removed. Why it works this way:
[ADR 0020](decisions/0020-human-verification-is-deployment-wide-and-fails-open-only-within-the-sign-in-budget.md),
"Amendment (2026-12-23)".

## What can go wrong

| You see | Meaning |
|---|---|
| No widget ever appears, and the log says "Human verification is configured (CHALLENGE_PROVIDER=...) but has no site key (CHALLENGE_SITE_KEY); no challenge will be required until it is fixed." | A key is missing. The other version of this line names the secret (`CHALLENGE_SECRET_KEY or CHALLENGE_SECRET_KEY_FILE`). Logged at most once a minute per node. |
| No widget ever appears, and the boot log says "CHALLENGE_PROVIDER is set to an unrecognized value" and ends "Expected a provider id: turnstile, recaptcha or a plugin's (a-z, 0-9, _)." | The value is not shaped like a provider id: a lowercase letter, then up to 31 lowercase letters, digits or `_`. Surrounding spaces and capitals are ignored, so `Turnstile` works. `mix kiln.plugins.doctor` fails on the same value before you deploy. |
| No widget ever appears, and the boot log says "Human verification is configured (CHALLENGE_PROVIDER="hcaptcha") but names no installed provider (installed: turnstile, recaptcha); no challenge will be required until it is fixed." | No installed provider has that id: a typo, or a plugin that is not installed or not registered in `:plugins`. The line lists the ids that are installed. `mix kiln.plugins.doctor` says the same before you deploy. |
| No widget ever appears, and the boot log says "... but names a provider that does not meet the provider contract: ..." | A plugin's provider failed Kiln's check, for example a script URL its own policy sources do not cover. The rest of the line names each problem. Fix or update the plugin; `mix kiln.plugins.doctor` lists the same problems. |
| The boot log says "A human-verification provider posts its token as ..., which the request log does not filter: add it to config :phoenix, :filter_parameters." (or `config :kiln_cms`) | An installed plugin's provider posts its token under its own field name, and the list the message names doesn't filter it. Error reports already scrub it; add it to that list as [Privacy](#privacy) shows. |
| The widget says "The human-verification check could not load." and, under it, "If you use a content blocker, allow challenges.cloudflare.com." (with reCAPTCHA, "allow www.recaptcha.net, www.gstatic.com.") | The provider's script did not load or never became ready: an ad or script blocker, or a network that blocks the provider. A blocker that swaps in an empty stand-in script gets the same line. Allowing the named hosts in the blocker, or on the network, fixes it. |
| The widget says "The human-verification check could not load." with no line about a content blocker | The script loaded, but the widget itself reported an error or refused to draw: this host missing from the provider's key, or a blocker that stops only the provider's frame, not its script. With reCAPTCHA, also a site key Google does not accept; its own widget says so (see the next row). |
| reCAPTCHA's widget shows "ERROR for site owner:" and a reason, such as "Invalid site key" | Google refused the site key on this host: a wrong `CHALLENGE_SITE_KEY`, a key that is not a v2 checkbox key, a host missing from the key's domains, or Google's published test site key, which no longer renders (see [Trying it on a development machine](#trying-it-on-a-development-machine)). |
| Every solved check is refused with "didn't pass" | Kiln refused the hostname the provider reported. Sign-in pages served on a host Kiln does not know as one of its own (behind a proxy that rewrites the host) need it in `CHALLENGE_HOSTNAMES`. A plugin's provider that reports no hostname at all has every token refused. |
| With Turnstile, every solved check is refused with "didn't pass", and the log says "Human verification (turnstile): the provider says the secret key is wrong" | `CHALLENGE_SECRET_KEY` isn't the secret of the widget that `CHALLENGE_SITE_KEY` names. Nobody who must pass the check can sign in, register or send a form until you correct it and restart, or replace the contents of the file `CHALLENGE_SECRET_KEY_FILE` names, which needs no restart. If you can't fix it at once, `KILN_CHALLENGE_DISABLED=1` and a restart turn every check off. Each node logs the line at most once a minute, when a check is asked for. `kiln_cms.challenge.verify.stop.count` shows `result="invalid"`. |
| With reCAPTCHA, every solved check is refused with "didn't pass", and the log says "Human verification (recaptcha): all 20 reCAPTCHA checks Google answered on this node in the current 5-minute window were refused as invalid" | First check `CHALLENGE_SECRET_KEY`. Google answers a wrong secret with the same code as a bad token (`invalid-input-response`), so Kiln can't tell the two apart; nobody is let through. Each node logs that line when Google refused every one of at least 20 checks it answered in a 5-minute window (windows start on the clock: :00, :05, :10…), at most once per window; fewer checks, or a single pass, logs nothing. Junk tokens a script posts to a public form, while no real visitor passes, can raise it too. The other causes: a token from a v3 key (its answer carries a score, which Kiln refuses), or the hostname as in the row above. `kiln_cms.challenge.verify.stop.count` shows `result="invalid"` for the first two and `hostname_mismatch` for the third. |
| The widget appears, but sign-ins go through whether or not it was solved, and the `fail_open` decision count climbs | Kiln cannot verify tokens, so it is treating the provider as down (see [When the provider is down](#when-the-provider-is-down)). Either the server cannot connect to the provider (an egress firewall, say), or the server can't read the secret key's file, or the provider named the secret as wrong in a `200` answer (Cloudflare uses a `400`, which refuses instead). For the last two the log says "could not use its secret key". Some problems on this server count the same way (see [What still counts as the provider being down](#what-still-counts-as-the-provider-being-down)). Check `kiln_cms.challenge.verify.stop.count` by `result`: `not_configured` is the secret, `timeout` or `transport` the connection, and `crashed` a check that crashed, for example because it couldn't load the CA certificates. |
| During a provider outage, sign-ins without a solved widget are refused with "Complete the human-verification check below, then sign in again." for up to half a minute, then let through | The node had not yet seen the provider fail. It probes at most once every 30 seconds (`outage_probe_interval`), and not within 30 seconds of a real answer to a sign-in or registration; see [When nothing has seen the provider fail yet](#when-nothing-has-seen-the-provider-fail-yet). With a plugin's provider there is no probe, so the refusals last until a submitted token comes back unavailable. |
| The widget never loads (a blocker, say), but sign-in goes through, and `kiln_cms.challenge.probe.stop.count` shows `timeout`, `transport`, `http_status`, `malformed_response` or `not_configured` | The probe found the provider unavailable from this server, so the attempt was let through as during any outage. If the provider is up for everyone else, look at the server's path to it: `timeout` or `transport` is usually the connection (an egress firewall, say), `not_configured` the secret. Any other `result` never lets an attempt through. |
| "The human-verification check is unavailable right now." on sign-in or registration, and the log says "Human verification could not run on this node (...)" | This server could not run the check. The log names the reason. Look it up in [When this server cannot run the check](#when-this-server-cannot-run-the-check). Don't assume another way to sign in will work until it is fixed. |
| The boot log says "Human verification is configured, but this server's CA certificates could not be loaded at boot", or that they "were still loading after the time boot waits for them" | Check that the server has a CA bundle, and its open-file limit. See [Certificates are loaded at boot](#certificates-are-loaded-at-boot). |
| "The human-verification check is unavailable right now." on sign-in, and the log says "Human verification is unavailable (...)" | The provider is down and this IP address has 20 or more failed sign-ins in 15 minutes. A passkey or a sign-in link still works. The log says "Human verification is unavailable (...); refusing password sign-ins from client addresses past the failure threshold until the provider answers." at most once a minute per node. |
| An office or school gets the check on every sign-in | Everyone behind one shared IP address (NAT) shares the address count: more than 5 failed sign-ins among them in 15 minutes and everyone there gets the check. On `/sign-in`, everyone on one network also shares the network count. See [Things to know](#things-to-know) and [What can go wrong with the failed sign-in count](#what-can-go-wrong-with-the-failed-sign-in-count). |

### Trying it on a development machine

Cloudflare publishes test keys that work on any host, including `localhost`.
A development build accepts their passes, so you can watch a check pass end
to end without a Cloudflare account:

1. Set the test keys in your shell, then start the server:

   ```sh
   export CHALLENGE_PROVIDER=turnstile
   export CHALLENGE_SITE_KEY=1x00000000000000000000AA
   export CHALLENGE_SECRET_KEY=1x0000000000000000000000000000000AA
   mix phx.server
   ```

   The variables are read in development (and skipped by the test suite).
2. Open `/sign-in` and sign in with a wrong password four times with the
   same email address. The fourth attempt asks for the check, and the widget
   appears.
3. Sign in with the right password. The sign-in goes through, and the log
   says once: "Human verification is using Cloudflare's test keys; hostnames
   and actions are not checked against this deployment."

| Site key | Secret key | What you see |
|---|---|---|
| `1x00000000000000000000AA` (passes) | `1x0000000000000000000000000000000AA` (passes) | The check passes, on sign-in, registration and forms alike. |
| `1x00000000000000000000AA` | `2x0000000000000000000000000000000AA` | "The human-verification check didn't pass." (Cloudflare refuses the token) |
| `1x00000000000000000000AA` | `3x0000000000000000000000000000000AA` | "didn't pass" (Cloudflare reports the token already spent) |
| `2x00000000000000000000AB` (always blocks) | any | The widget fails and produces no token. Submitting gives "Complete the human-verification check below, then sign in again." |

Cloudflare's test answers report the hostname `example.com` and no action,
which a real deployment refuses: the host is not one it serves, and
Turnstile's answers must name the action the widget was drawn for. The line
`config :kiln_cms, KilnCMS.Challenge, test_keys: true` in `config/dev.exs`
relaxes those two checks, and only when all five of these hold:

- `test_keys` is exactly `true`;
- the build is a `:dev` or `:test` one;
- the provider is the built-in Turnstile (not reCAPTCHA, not a plugin's);
- the site key is one of Cloudflare's test site keys;
- the secret is one of Cloudflare's test secrets.

Then the hostname must be `example.com` instead of one of this deployment's
hosts, and an answer without an action is accepted. An answer that names a
different action is still refused, and the always-fails and already-spent
test secrets still refuse. Because those two checks are relaxed, a pass with
the test keys says nothing about your hostnames: to test those, use a real
widget on a staging host.

A release (`MIX_ENV=prod`) ignores `test_keys` and treats the test keys like
any other token not solved on this deployment. If the setting reaches one, for
example through a copied config or an overlay's, the boot log says
"`test_keys` is set for KilnCMS.Challenge, but this is not a development
build, so it is ignored: Cloudflare's test keys are refused like any other
token that was not solved on this deployment. Remove the setting."

Google publishes reCAPTCHA test keys too, but only the secret is still
useful. As of November 2026, the test **site key**
(`6LeIxAcTAAAAAJcZVRqyHh4xEFDxXsXjsVFDwIm6WhB`) no longer renders: the
widget shows "ERROR for site owner: Invalid site key", so it cannot produce
a token. The test **secret** (`6LeIxAcTAAAAAGG-vFI1TnRWxMZNFuojJ4WifJWe`)
still answers every verification with success, and reports the hostname `testkey.google.com`, which
Kiln refuses unless you list it:

```sh
CHALLENGE_PROVIDER=recaptcha
CHALLENGE_SECRET_KEY=6LeIxAcTAAAAAGG-vFI1TnRWxMZNFuojJ4WifJWe
CHALLENGE_HOSTNAMES=testkey.google.com
```

That exercises the server side, for example a headless client sending any
`challenge_token`. To try the widget end to end, create a real v2 checkbox
key with your development hostname (such as `localhost`) in its domains.
Never leave `testkey.google.com` in `CHALLENGE_HOSTNAMES` on a real
deployment.

## Things to know

- **Shared addresses.** The IP count is per address (per `/64` for IPv6),
  so an office, school or mobile network behind one address shares it. More
  than 5 failed sign-ins from there in 15 minutes and everyone there sees the
  check for the rest of the window. During a provider outage, 20 failures
  from there refuse password sign-in for that address; passkeys and sign-in
  links keep working.
- **A right password hands back only its own free attempt.** A successful
  password sign-in gives the address back the free attempt that same attempt
  used, in the current window. An attempt that used none (the API sign-in with
  `CHALLENGE_API_SIGN_IN` off, say) gives nothing back, and nothing is given
  back once the address has failed 5 times in the window.
- **API failures count toward the outage limit.** Failed sign-ins on
  `POST /api/auth/sign_in` count toward the 20-failure limit for their IP
  address even when `CHALLENGE_API_SIGN_IN` is off. They do not count toward
  the address's 5 free attempts. They do count toward their network's and
  the installation's failed sign-ins, so they can make `/sign-in` ask for a
  check on that network, or everywhere
  ([Failed sign-ins across many accounts](#failed-sign-ins-across-many-accounts)).
- **A refused attempt costs nothing.** An attempt refused for want of a check
  does not use up the account's sign-in budget, so an attacker who never
  solves one cannot lock the owner out with it.
- **An unlock link does not give back the free attempts.** An emailed
  [unlock link](account-administration.md#lift-a-sign-in-pause-by-email)
  lifts the account's sign-in pause, but the address keeps the attempts it has
  already used toward the check. After an unlock the next password sign-in
  usually asks for a check: the link proves the mailbox, not that a person is
  at the keyboard. A successful sign-in or a completed password reset resets
  the count, as before.
- **Security log.** A token that did not pass is a **Failed sign-in**
  (`sign_in_failed`) with reason `challenge_failed`; a refusal because the
  provider was down, or because this server could not run the check, is reason
  `challenge_unavailable`. Both are sampled like
  wrong passwords. A check merely being asked for records nothing. See
  [The security log](security-events.md).
- **Metrics.** `kiln_cms.challenge.decision.count`,
  `kiln_cms.challenge.verify.stop.*` and `kiln_cms.challenge.probe.stop.*`; see
  [Observability](observability.md#human-verification). The failed sign-in
  count emits `[:kiln_cms, :sign_in, :velocity]`; see
  [Observability](observability.md#failed-sign-ins-across-many-accounts).
- **Upgrading and rolling back.** Sign-in and registration need no
  migration. The form setting adds a `challenge` column to `forms` and to
  `form_submissions` (`mix ash.migrate`). Nothing changes until a provider is
  configured, by you or by a site, and rolling the pin back simply stops
  asking, on forms too:
  a form that asked for a check acts on every submission again. The outage
  probe needs nothing either; an older release simply does not send it.
  The failed sign-in count across accounts needs no migration either. From
  the release that added it, the per-address count is kept per `/64` for
  IPv6 under a new key, so every address's count starts again at zero in the
  window the upgrade lands in, and again after a rollback.
  The installation-wide check and the known-device cookie (1.17) need no
  migration either. The installation-wide check is on by default from the
  upgrade, wherever a provider is usable: set
  `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` before upgrading to keep only the
  alert. The API sign-in's per-client count of attempts on an address is
  kept under a new key, so it starts at zero. Rolling back stops the
  installation-wide check and the API's per-client count; browsers keep
  their known-device cookies, which an older release never reads.
  A site's own keys (#2505) add a table, `site_challenge_settings`
  (`mix ash.migrate`), and change nothing until a site admin saves something.
  An older release ignores the table: after a rollback every site's forms use
  the operator's provider again, or ask for nothing if there is none.
- **Rolling deploys.** Each node decides by its own release and has its own
  `outage_window`, so while a deploy runs, two nodes can treat the same problem
  differently. An older release can count a check it could not run, or a
  failed lookup, as the provider being down. Until every node runs the
  release with the failed sign-in count across accounts, old and new nodes
  keep separate per-address counts, and only new nodes count failed sign-ins
  per network and for the installation. Likewise, until every node runs 1.17, only
  upgraded nodes issue known-device cookies, ask for the check under
  installation-wide pressure, and honour a cookie. And until every node runs
  the release with sites' own keys, old nodes draw and verify a site's forms
  with the operator's provider whatever the site saved. A form drawn by one
  kind of node and sent to the other fails its check, so save a site's keys
  only once the deploy has finished.

See also the [threat model](threat-model.md#human-verification-2249).
