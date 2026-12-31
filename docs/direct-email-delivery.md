# Sending email from KilnCMS — operator guide

KilnCMS sends transactional email — sign-in / magic links, password resets,
email-confirmation, and content-workflow notifications. This guide covers how
to configure delivery and, if you use the built-in MTA, how to get mail
actually landing in inboxes.

> **There is no SMTP *server* to run.** KilnCMS is **send-only**: it never
> listens for inbound SMTP, has no mailbox, and starts no mail daemon. You
> either point it at an external relay, or let it deliver straight to
> recipients. Nothing here opens a port or accepts mail — "direct mode" is an
> outbound client, not a server. Replies and bounces go to your `From`
> address, hosted wherever you already keep that mailbox.

## The three modes

| Mode | Select with | What it does |
|---|---|---|
| **Local** (default) | nothing set | Dev-only in-memory mailbox. In a prod release, requests still succeed but **no mail is delivered** — every send just fails in the background queue. The app logs a warning at boot when this is the case. |
| **Relay** | `MAIL_MODE=smtp` (or just `SMTP_HOST`) | Hands each message to an external SMTP server (Postmark, SES, Mailgun, Gmail, your own Postfix…). The relay handles deliverability. **Recommended for most deployments.** |
| **Direct** | `MAIL_MODE=direct` | Built-in MTA: looks up each recipient domain's MX servers and delivers on port 25, DKIM-signing every message. No third party — but you own deliverability (DNS + IP reputation). |

All three queue delivery through Oban (the `mail` queue) — the triggering web
request never blocks on the SMTP dialog, and transient failures retry with
backoff.

Every variable named here is documented in
[environment-variables.md](environment-variables.md); this guide is the
narrative version.

---

## Relay mode (recommended)

Point KilnCMS at any SMTP relay. Minimum config:

```bash
MAIL_MODE=smtp                 # optional — setting SMTP_HOST alone implies it
SMTP_HOST=smtp.postmarkapp.com
SMTP_USERNAME=<token-or-user>
SMTP_PASSWORD=<token-or-pass>
MAIL_FROM_EMAIL=cms@example.com
MAIL_FROM_NAME=Example CMS     # optional, defaults to "KilnCMS"
```

TLS is on by default (STARTTLS on port 587). Override the port with
`SMTP_PORT`, or set `SMTP_TLS=false` only for a local/dev relay that can't do
TLS.

Leave the relay's TLS versions alone. If your deployment sets the mailer's TLS
options in `config/project.exs`, don't limit `versions` to TLS 1.2 there:
Erlang refuses that next to an option Kiln sets for TLS 1.3, and every email
then fails with `tls_failed`. Kiln logs a warning at boot when it finds the
two together ([what to do](#mail-fails-with-tls_failed)).

Provider notes:

- **Postmark** — `SMTP_HOST=smtp.postmarkapp.com`, port 587, and use your
  **Server API token** as both username and password.
- **Amazon SES** — `SMTP_HOST=email-smtp.<region>.amazonaws.com`, port 587,
  with SMTP credentials (not your AWS keys — generate SMTP creds in the SES
  console). Verify your `From` domain/address in SES first.
- **Mailgun** — `SMTP_HOST=smtp.mailgun.org`, port 587, SMTP username/password
  from the domain's settings.
- **Gmail / Google Workspace** — `SMTP_HOST=smtp.gmail.com`, port 587, an
  **app password** (not your account password). Low sending limits; fine for a
  tiny site.

That's the whole setup for relay mode — the relay owns SPF/DKIM/DMARC. Skip to
[Monitoring delivery](#monitoring-delivery). Everything below is for direct
mode.

---

## Direct mode (built-in MTA)

With `MAIL_MODE=direct`, KilnCMS delivers straight to recipients' mail servers
and DKIM-signs each message. Your side of the deal is a handful of DNS records
and a host that allows outbound port 25. Everything is driven from the
admin page at **`/editor/mail`** (admin role only).

### Should you use direct mode?

Prefer **relay mode** if any of these apply:

- **Your host blocks outbound port 25** — Fly.io always; AWS, GCP,
  DigitalOcean, and Hetzner by default (some unblock on request). The
  preflight button on `/editor/mail` tells you definitively.
- You **can't set reverse DNS (PTR)** for your server's IP.
- You need **high deliverability from day one** — a fresh IP with no sending
  history often lands in spam at Gmail/Outlook until it warms up, no matter
  how correct your DNS is.

Direct mode fits KilnCMS's minimal-ops goal for **transactional volume** from a
**stable IP** you control the PTR for — typically a VPS or bare metal. It is
not built for bulk/marketing sending.

### Setup

1. **Environment** — set `MAIL_MODE=direct` and `MAIL_FROM_EMAIL`
   (e.g. `cms@example.com`; its domain becomes the sending and DKIM domain).
   Optionally set `MAIL_HELO_HOST` (defaults to `PHX_HOST`) — it must match
   the PTR record below. Boot the release.
2. **DKIM key** — on `/editor/mail`, pick a key provider:
   - **Environment variable** or **file** *(recommended for production)* —
     point the page at a var like `DKIM_PRIVATE_KEY` or a mounted secret like
     `/run/secrets/dkim.pem` holding a **PKCS#1 RSA PEM**. Generate one with
     `openssl genrsa -out dkim.pem 2048`; if you have a PKCS#8 key
     (`BEGIN PRIVATE KEY`), convert it with
     `openssl rsa -in key.pem -traditional -out dkim.pem`. The page checks the
     source and derives the public key from it.
   - **Database** *(zero-ops default)* — click **Generate key**. The private
     key is stored sealed (AES-256-GCM) with a key derived from
     `SECRET_KEY_BASE`, so **rotating `SECRET_KEY_BASE` orphans the key**
     unless you follow the [rotation procedure](secrets-rotation.md#secret_key_base),
     which keeps the old value readable and re-encrypts the key under the new
     one (`mix kiln.vault.reencrypt`). If it was orphaned anyway, regenerate it
     and republish DNS. Env/file providers are immune to this.
3. **Server IP** — enter your server's public IPv4 address. It drives the SPF
   suggestion and the PTR check.
4. **DNS records** — publish the four records the page lists (copy-paste). See
   the worked example below for what they look like filled in.
5. **Verify** — click **Verify now** until the checks are green, run the
   **port-25 preflight**, then **send a test email**. For an outside opinion on
   deliverability (SPF/DKIM/DMARC scoring), send one to
   [mail-tester.com](https://www.mail-tester.com).

### Worked example

Sending domain `example.com`, server IP `203.0.113.9`, HELO host
`mail.example.com`, DKIM selector `kiln202607a1b2` (the page generates the
selector for you). The four records:

| Purpose | Type | Host / name | Value |
|---|---|---|---|
| SPF | `TXT` | `example.com` | `v=spf1 ip4:203.0.113.9 -all` |
| DKIM | `TXT` | `kiln202607a1b2._domainkey.example.com` | `v=DKIM1; k=rsa; p=MIIBIjANBgkq…` *(the page's exact value)* |
| DMARC | `TXT` | `_dmarc.example.com` | `v=DMARC1; p=quarantine; rua=mailto:cms@example.com` |
| PTR | `PTR` | `203.0.113.9` | `mail.example.com` |

The first three go in your **DNS zone**. The **PTR record is different** — it
lives in your **hosting provider's control panel** (reverse DNS / rDNS for the
IP), *not* your DNS zone, because you don't control the `in-addr.arpa` zone for
your provider's IP block.

### Key rotation

**Rotate key** (database provider) generates a new key **and a new selector**,
so the old DNS record can stay published while already-sent mail still
verifies. Publish the new record, then remove the old one after a few days.
For env/file providers, swap the key material at the source and re-save — the
selector rotates automatically whenever the key material actually changes.

---

## Understanding the verification checks

Each row on `/editor/mail` reports one of four states. `ok` and `skipped` need
no action; `check` (warn) and `fail` do.

| Check | `ok` | `check` (warn) | `fail` |
|---|---|---|---|
| **SPF** | The record names your IP exactly (`ip4:<your-ip>`). | A record exists but doesn't name your IP *directly* — it uses `include:`/`redirect`/a CIDR range, which this check doesn't evaluate. Confirm coverage yourself. | No `v=spf1` record found. |
| **DKIM** | The TXT at your selector matches the configured key. | *(shown as `skipped`)* No key generated/configured yet. | No record at the selector, **or** a different public key is published (often a stale record after rotation, or DNS still propagating). |
| **DMARC** | A `v=DMARC1` record exists at the domain or its parent org domain. | No DMARC record — mail can still flow, but Gmail/Yahoo bulk-sender rules increasingly expect one. | — |
| **PTR** | Reverse DNS round-trips (IP → name → IP) and matches your HELO host. | It round-trips but the PTR name differs from `MAIL_HELO_HOST` — align them for best deliverability. | No PTR, an invalid IP, or the name doesn't resolve back to the IP. |

The **port-25 preflight** is separate:

- **ok** — a probe MX answered; outbound port 25 works.
- **check** (warn) — KilnCMS *connected* to a probe MX but got a non-`220`
  greeting (e.g. a `554`). The port is open; this is almost always **IP
  reputation** (your IP is on a blocklist), not a blocked port. See
  troubleshooting.
- **fail** — couldn't reach any probe MX. Your host almost certainly **blocks
  outbound port 25**; use relay mode.

---

## Troubleshooting

**Everything is green but test mail lands in spam.**
Deliverability isn't just DNS. A fresh sending IP has no reputation, and
mailbox providers distrust it until it warms up (see the note below). Send a
test to [mail-tester.com](https://www.mail-tester.com) for a scored breakdown,
and check your IP against the [Spamhaus lookup](https://check.spamhaus.org).
Give it days of low, steady, genuinely-wanted mail.

<a id="mail-fails-with-tls_failed"></a>

**Every email through the relay fails with `tls_failed`.**
The TLS handshake with the relay didn't finish, so nothing was sent and Kiln
never signed in. Look for these, in this order:

1. **A boot warning that starts "The mailer's TLS options".** Your
   `config/project.exs` limits the mailer to TLS 1.2:

   ```elixir
   # Remove this, or add :"tlsv1.3" to the list:
   config :kiln_cms, KilnCMS.Mailer, tls_options: [versions: [:"tlsv1.2"]]
   ```

   Kiln sets `middlebox_comp_mode: false` on the relay connection, and Erlang
   refuses that option when TLS 1.3 is not among the versions. Remove the
   override and rebuild. It was a workaround for relays that Kiln has worked
   with since v1.19.0
   ([upgrade note](changelog/v1.19.0.md#smtp-tls-override-upgrade)).
2. **A certificate Kiln can't verify**: self-signed, or issued for another
   name than `SMTP_HOST`. Fix the name or the certificate.
   `SMTP_TLS_VERIFY=false` keeps the encryption but skips the check, so use it
   only for a relay you control.
3. **`KILN_CRYPTO_PROFILE=pq_required`** with a relay that has no hybrid
   post-quantum key exchange. `mix kiln.crypto.check` says whether the relay
   accepts it ([Security posture](security-posture.md#require-post-quantum-key-exchange)).

**Port-25 preflight fails.**
Your host blocks outbound port 25. OVH and Hetzner unblock on a support
request; AWS via the "Request to remove email sending limitations" form; Fly.io
does not unblock at all. If you can't unblock it, switch to `MAIL_MODE=smtp`
with a relay — direct mode cannot work on that host.

**Port-25 preflight *warns* ("reachable, but rejected the greeting").**
The port is open but a probe MX greeted you with a `554` — your IP is almost
certainly on a blocklist. Look it up on Spamhaus, request delisting, and warm
the IP up. Switching to a relay also sidesteps this.

**DKIM check fails right after rotating.**
Two usual causes: (1) DNS hasn't propagated yet — wait and re-verify; (2) the
published `p=` value doesn't match — re-copy the exact record the page shows.
Note that rotation uses a *new selector*, so the check queries the new name;
if you republished under the old selector, publish the new one too.

**SPF shows `check` (warn), not `ok`.**
Your record covers the IP through an `include:` or CIDR rather than naming it
directly. That's fine — the check just can't confirm indirect coverage. Verify
manually (e.g. with an SPF checker) or add an explicit `ip4:<your-ip>`.

**PTR shows `check` (warn).**
Reverse DNS resolves but to a name other than your HELO host. Set
`MAIL_HELO_HOST` to the PTR name (or set the PTR to your HELO host in your
provider's panel) so they match.

**Mail is minutes late on first send to a domain.**
Normal — that domain **greylists** (deliberately rejects the first attempt to
deter spam). KilnCMS retries on a backoff tuned for exactly this; the message
arrives on a later attempt.

**Registration/reset succeeds but the user never gets the email.**
Delivery is queued, so the request succeeding doesn't mean mail was sent. Check
[monitoring](#monitoring-delivery): a `cancelled` job means a hard 5xx reject
(look at the logged reason), a `discarded` job means retries were exhausted
(a relay that kept refusing our password, TLS or sender ends up here too),
a `completed` job whose log line says `not sent: suppressed` means the
address is on a suppression list (clear it under **Delivery health**), and if
you're in **local** mode (no relay/direct configured) *nothing* is
delivered — the app logs a warning about this at boot.

---

## Monitoring delivery

- **The Delivery health panel** on `/editor/mail` — recent permanent failures
  (with the recipient domain and redacted reason) and the **suppressed
  addresses** below (see next section). The first place to look when mail
  isn't arriving.
- **Logs** — every job's start, stop and failure is logged (`"source":"oban"`
  JSON lines, failures at `warning`), so job failures show up in the
  application logs. The lines name the worker, queue, job id and attempt, never
  the job's arguments, so no recipient address or subject reaches the log; an
  error message has email addresses replaced with `<redacted>`. A permanent
  (5xx) reject additionally logs a `Mail permanently rejected …` warning with
  the (address-redacted) SMTP reason. A mail job skipped because its address
  is suppressed logs `Mail job <id> not sent: suppressed`.
- **The `oban_jobs` table** — the source of truth for delivery state. `state`
  is `completed`, `retryable` (will try again), `cancelled` (a hard 5xx, or a job
  queued by a release before 1.11 whose arguments are no longer read — the
  message won't be retried), or `discarded` (retries exhausted).
- **Telemetry** — hard bounces emit `[:kiln_cms, :mail, :bounced]` with the
  recipient domain(s) and a redacted reason; wire it into your metrics if you
  want bounce alerting.
- **Relay alerts** — two failures mean *no* mail is going out, and each raises
  one `Logger.error` and Sentry message (at most every 15 minutes) instead of
  one per job: the relay or MX being unreachable
  (`[:kiln_cms, :mail, :relay_unreachable]`), and the relay refusing our side
  of the dialog — a failed AUTH after a password rotation, STARTTLS, or the
  sender address (`[:kiln_cms, :mail, :relay_refused]`, with the redacted
  reason). Either way the queued mail keeps retrying for ~16 hours, so fixing
  the relay in that window delivers it.
- **Retention** — finished mail jobs are pruned after **7 days** (mail job
  args contain rendered token URLs, so they aren't kept indefinitely). If you
  need a longer audit window, adjust the `Oban.Plugins.Pruner` `max_age` in
  `config/config.exs`.

### Bounce suppression

When a message is **permanently rejected because of its recipient** (a 5xx hard
bounce whose enhanced status says the address is dead — `5.1.1` "user
unknown", `5.1.2` no such domain, `5.2.1` mailbox disabled, and the like),
KilnCMS records that address on a **suppression list** and skips it on future
sends. This stops the system from re-mailing a known-dead address on
every subsequent password reset or notification, which wastes retries and
signals spamminess to receivers.

Only a reject that names the recipient suppresses it. The list is instance-wide
and outlives the message, so a wrong entry quietly stops someone's mail:

- A relay refusing **us** — AUTH failing (a rotated `SMTP_PASSWORD`), TLS, the
  `From` address, SPF/DKIM/DMARC — retries and raises a relay alert (see
  [monitoring](#monitoring-delivery)); nobody is suppressed.
- Any other 5xx — a spam filter, a full mailbox, a reply with no enhanced
  status to say whose fault it is — cancels that one message and suppresses
  nobody.

Mail queued through the pipeline (account mail such as sign-in links and
password resets, and invitations) is checked when it is queued, and again
when it is sent, so an address that hard-bounces while its message waits or
retries is not mailed. No kind of mail is exempt: a password reset to a
suppressed address is not sent either. The workers that build their own mail
check when they send: newsletters, workflow
and task mail (#3036), form notifications and autoresponders, automation
email (#3051), and backup reports to platform admins (#2229, the
instance-wide list only, since they go through the instance relay). A
suppressed address there is skipped and not listed as a delivery failure under **Delivery health**: a newsletter job is canceled,
the others complete without sending. A suppression list that cannot be read
retries the job instead of sending past it.

Suppressed addresses are listed on `/editor/mail` under **Delivery health**.
If an address was suppressed in error (or the mailbox is fixed), click
**Remove** and it can receive mail again. Suppression is by address and
case-insensitive; the admin test-send is *not* suppressed, so you can always
re-test a fixed address.

Erasing an account removes its address from this list and from every site's
list (#3036). If the address is mailed again by anything that checks the
lists, at most one more hard bounce per relay follows, which suppresses it
again. An account erased before v1.14.0 keeps its rows;
click **Remove** to clear one by hand. Why erasure drops the rows:
[ADR 0091](decisions/0091-erasure-drops-the-erased-address-from-the-suppression-lists.md).

#### Sites on their own relay

A site that sends through its own SMTP relay (`/editor/site-mail`) keeps its
own suppression list (#1562). A reject from *that* relay naming the recipient
puts the address on the site's list, never on the instance-wide one above.

Which mail each list can stop:

| List | Written from | Stops |
|------|--------------|-------|
| Instance-wide (`/editor/mail`) | the operator's relay (or direct MX) | every site's mail, and account mail |
| A site's own (`/editor/site-mail`) | that site's relay | that site's mail only |

A site's relay is a server the site chose, and it may answer 550 to any
address. If it could write the instance-wide list, one site could stop an
address getting anything from any site, password resets included. So a site's
list is consulted only for mail sent for that site: its newsletters and their
confirmations, its workflow and task mail (#3036), its form notifications and
autoresponders, and its automation email (#3051). Account mail (sign-in
links, password resets, confirmations, sign-in alerts) carries no site and
never reads a site's list, and no site reads another's. The same rule decides what suppresses: only a reject naming
the recipient.

The site's admins see its list, and its recent failures by recipient domain,
under **Delivery health** on `/editor/site-mail`, and **Remove** clears an
entry there. Each failure is badged **hard bounce**, **gave up** (retries
exhausted) or **not sent** (a job queued by a release before 1.11, which this
release cancels without trying to deliver it, #3888, #3045); `/editor/mail` uses
the same badges. Account mail, invitations and newsletter confirmations of that
age are among them. Their address is dropped, so they are listed under the
domain "unknown".

## If Kiln refuses the mail key

Kiln seals the mail signing key together with where it comes from, and notices when the
settings row in the database says something else. Mail is still signed with the key the row
names, so delivery carries on. What stops is signing content with it, if you
[set that up](provenance.md) (`signing_key: :dkim`). Until you settle the key:

- new content is served unsigned
- content the key signed earlier can't be verified, and neither can history anchors
- `GET /api/provenance/public-key` doesn't publish the key

A key of its own for content (`KILN_PROVENANCE_KEY_FILE`) isn't affected.

### After an upgrade from 1.19.0 or earlier

Those releases sealed nothing, so settle the key once. Do it once every node runs the new
release: an older one can't read a sealed key, and sends mail unsigned.

**With several sites, set `KILN_CONSOLE_HOST` before you rotate**
([how](multi-tenancy.md#serving-the-console-from-its-own-host)). Without it `/editor/mail` refuses every change.

**A key stored in Kiln: rotate it.** Click **Rotate key** on `/editor/mail` and publish
the new DNS record. Then delete the old record: after a few days, so that mail on its way
still verifies, or at once if you think somebody took the key. As long as the old record is
there, whoever has the old key can sign mail as your domain. Earlier releases stored the key
in a way that let someone who can write to your database take it, and older backups still
hold it like that. Do this also if you don't sign content.

If you sign content with it, note the old key's id **before you rotate**
(step 1 of keeping a key, below), then decide what happens to it:

- If nobody else can have had access to your database or a backup, register its public
  half as [retired](provenance.md#rotate-a-key-you-mounted), and what it signed keeps
  verifying. Kiln never shows the private key, so take the public half from
  `public_key_pem` in a saved answer of `GET /api/provenance/public-key`, or make the file
  from the `p=` value of your DNS record:

  ```bash
  echo '<the p= value>' | openssl base64 -d -A | openssl pkey -pubin -inform DER -out old-mail-key.pub.pem
  ```

  Don't take it from the database without checking it against one of those. Make the file
  before you delete the old DNS record: Kiln doesn't keep the public half either.
- Otherwise [revoke it](provenance.md#revoke-a-key-you-no-longer-trust). Someone who has the
  key could sign content that verifies for as long as it is registered.

**A key stored in Kiln that you want to keep:** do this only if nobody else can have had
that access, because accepting the key doesn't take it away from them. The DNS record stays
the same.

1. See the key's id and where it comes from. This changes nothing:

   ```bash
   /app/bin/kiln_cms rpc "KilnCMS.Release.trust_dkim_key()"
   ```
2. Compare the id with a copy kept outside the database: your DNS record, or `key_id` in an
   old answer of `GET /api/provenance/public-key`. An answer saved just before the upgrade
   came from the same database, so it proves little. The id is the SHA-256 of the
   record's `p=` value, decoded:

   ```bash
   echo '<the p= value>' | openssl base64 -d -A | openssl dgst -sha256
   ```

   The id printed is the stored key's, whoever put it there, so it proves nothing by itself.
3. If they are the same, accept the key:

   ```bash
   /app/bin/kiln_cms rpc 'KilnCMS.Release.trust_dkim_key("sha256:4f1c…")'
   ```

**An environment variable or a file:** nothing to do if the key signs only mail. Kiln
doesn't check the source then, so before you publish a DNS record, see for yourself that
`/editor/mail` shows the file or variable you set. If the key signs content too, accept
it with the same steps. Check that the file or variable printed is the one you set.

If the key signs content, fire everything again afterwards, because what was fired meanwhile
is unsigned. If you came from a release before 1.19.0, first have Kiln make its second
signing key, or content gets one signature instead of [two](provenance.md). Kiln also does
that by itself about ten minutes after you settle the key. With a key there already, the
first command changes nothing. The second has to print `:available`:

```bash
/app/bin/kiln_cms rpc "KilnCMS.Provenance.GenerateMlDsaKeyWorker.perform(%Oban.Job{})"
/app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.MlDsaKey.status())"
/app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"   # mix kiln.refire_all
```

### When you set a file or a variable

Saving one on `/editor/mail` is enough for mail. To sign content with it, accept it once
with the steps above. An administrator's account alone isn't enough for that, on purpose.
Saving the same source again keeps it accepted.

### At any other time

If you didn't just upgrade, change the source, change `SECRET_KEY_BASE` or restore an older
backup, someone changed the row outside Kiln. Find out who can write to your database.
Then replace the key, and don't publish the DNS record the page shows until you have: for a
key stored in Kiln click **Rotate key**. If the page shows a file or variable you didn't
set, enter the right one again, or choose **Database** and click **Generate key**. If you sign
content with it, [revoke the old key](provenance.md#revoke-a-key-you-no-longer-trust) as
well: rotating alone isn't enough, because someone who can write to your database can put an
older row back.

### If you roll back

1.19.0 and earlier can't read a key stored in Kiln that a newer release generated or
accepted. They send mail unsigned, and **Rotate key** there answers that there is no key.
If the key signs content, content is served unsigned there too, and what the key signed
can't be verified. A file or a variable keeps working. Upgrade again and the key works, with
nothing to accept; if it signs content, fire everything again. If you have to stay on the older release, set a file or a
variable as the source there.

- Change the image only. Kiln refuses to roll the database migration back while it holds the
  only copy of a key.
- Don't change `SECRET_KEY_BASE`, because the older release doesn't re-encrypt this key. If
  you did, run `mix kiln.vault.reencrypt` again after the upgrade, with the old secret.

## Operational notes

- **Async bounces** (rejected *after* the receiving server accepted the
  message) are delivered to your `From` mailbox, wherever it's hosted — KilnCMS
  receives no email.
- **IP warm-up** — expect some spam-foldering from a fresh IP for the first
  days/weeks even with all-green DNS. Transactional volume warms up quickly.
- **Unsigned fallback** — if DKIM is configured but the key can't be resolved
  at send time (deleted secret, rotated `SECRET_KEY_BASE`), mail goes out
  **unsigned** with a logged warning rather than failing. Losing a signature
  hurts deliverability; losing a password reset is worse. The `/editor/mail`
  page surfaces the unresolvable key so you can fix it.

---

*Implementation/design background: [direct-email-delivery-plan.md](direct-email-delivery-plan.md).
Authorization for the settings resource: [policy-matrix.md](policy-matrix.md).*
