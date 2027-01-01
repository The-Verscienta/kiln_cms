# Post-quantum key exchange

Encrypted traffic recorded today can be decrypted later, once a quantum
computer can break the classical key exchange that protected it. For health
records, and other data that stays sensitive for years, that is the risk to
close first. The fix is a **hybrid** key exchange: ML-KEM-768 (FIPS 203)
together with X25519, so the session stays safe as long as either one holds.

Kiln offers the hybrid on every connection it opens, and can be told to
refuse classical key exchange on the links that carry the most sensitive
data ([Security posture](security-posture.md#post-quantum-key-exchange)). This
guide covers the two links Kiln can't decide alone, the edge in front of it
and the Postgres server, and ends with a checklist for sites that hold
health data.

## The edge

Whatever terminates HTTPS in front of Kiln (a CDN, a platform's proxy, or
your own reverse proxy) decides the key exchange between the visitor's
browser and your site. Kiln never sees that handshake. Current browsers
offer `X25519MLKEM768`, so the edge only has to accept it.

The table says what each edge Kiln documents does, as of 2026-12-16.
**Seen** means a handshake from outside negotiated `X25519MLKEM768`;
**docs** means the vendor's documentation or source code says so, without
a handshake to confirm it. Check yours either way, as
[below](#check-what-the-edge-negotiated).

| Edge | Hybrid by default | To turn it on, or keep it on | Source |
|---|---|---|---|
| Cloudflare (proxied hostname) | Yes, with TLS 1.3 on | Keep TLS 1.3 on. Cloudflare's connection to your origin is separate: see [below](#cloudflare-in-front-of-your-own-proxy) | docs |
| Caddy 2.10 or later | Yes | Leave `curves` unset. A `curves` list replaces the default, so if you set one, include `x25519mlkem768` | docs |
| Traefik 3, built with Go 1.24 or later (3.5 on) | Yes | Leave `curvePreferences` unset. Naming the hybrid groups in it needs 3.7.21 or 3.8.1 | docs |
| Coolify | Yes | Its default proxy is Traefik 3.8 with no `curvePreferences`; Caddy, if you switched to it, is also covered | docs |
| nginx on OpenSSL 3.5 or later | Yes | Leave `ssl_ecdh_curve` at `auto`. A list such as `X25519:prime256v1` silently drops the hybrid; to name one, use `?X25519MLKEM768/X25519:secp384r1:prime256v1` | docs |
| HAProxy on OpenSSL 3.5 or later | Probably | With neither `curves` nor `ecdhe` set, OpenSSL's defaults apply, which include it (read from the source, not tested). To be explicit: `ssl-default-bind-curves X25519MLKEM768:X25519:P-256` | docs, **verify** |
| Fly.io | Yes, since 2026-12-07 | Nothing to set | seen |
| Render (`*.onrender.com`) | Yes; served through Cloudflare | Nothing to set. A custom domain on Render was not tested | seen, **verify** custom domains |
| DigitalOcean App Platform | Unknown | | **verify** |
| Railway | Unknown | | **verify** |

An edge on an OpenSSL older than 3.5 (Ubuntu 24.04 ships 3.0) can't offer
the hybrid at all, whatever its settings: upgrade it, or put a CDN in front.

### Cloudflare in front of your own proxy

With Cloudflare proxying the site, there are two handshakes: the visitor to
Cloudflare, and Cloudflare to your origin (Traefik, Caddy or nginx on your
server). The second one carries the same data.

- **Automatic key exchange** (SSL/TLS → Overview → Configure → *Origin
  connection & post-quantum encryption*) lets Cloudflare use the hybrid
  with an origin that supports it. It is on by default.
- To **require** it, set the zone's origin compliance mode to `pqh`
  (`PUT /zones/{zone_id}/settings/origin_tls_compliance_modes` with
  `["pqh"]`). An origin that can't do the hybrid then fails with error 525.

Your origin still has to support the hybrid itself (the rows above).

### Check what the edge negotiated

From any machine with OpenSSL 3.5 or later, offer only the hybrid group:

```bash
echo | openssl s_client -connect cms.example.com:443 -servername cms.example.com -tls1_3 -groups X25519MLKEM768 2>&1 | grep -E "Negotiated TLS1.3 group|alert"
```

`Negotiated TLS1.3 group: X25519MLKEM768` means the edge accepts it. A
`handshake failure` alert means it doesn't. Run without `-groups`, a
classical handshake shows `Peer Temp Key: X25519, 253 bits` instead.

`mix kiln.crypto.check` makes the same test as its **Site (inbound)** row
([Security posture](security-posture.md#check-the-other-side-of-each-link)).
With Cloudflare in front, both test only the visitor's side; Cloudflare's
dashboard shows the origin side.

## Postgres

Kiln offers the hybrid to Postgres, but **Postgres doesn't accept it by
default**, even on OpenSSL 3.5. You need all three:

1. **Postgres 18 or later.** Postgres 17 and earlier take a single classical
   curve in `ssl_ecdh_curve` and can't offer the hybrid.
2. **Postgres linked against OpenSSL 3.5 or later.** On an older OpenSSL, a
   setting that names the hybrid stops Postgres from starting.
3. **The hybrid in `ssl_groups`.** Its default is `X25519:prime256v1`.

In `postgresql.conf`:

```ini
# Accept the hybrid, and classical key exchange from clients without it:
ssl_groups = 'X25519MLKEM768:X25519:prime256v1'

# Or require it (every client, pg_dump and psql included, must offer it):
# ssl_groups = 'X25519MLKEM768'
```

Reload Postgres (`SELECT pg_reload_conf();`) and check its log for an SSL
error, then run `mix kiln.crypto.check`: its **Postgres** row must read
**PASS**. Postgres hands the value to OpenSSL as it is, so OpenSSL's group
names and syntax apply. This was read from the Postgres source and docs, not
tested on a live server; check it against your version.

`ssl_groups` decides more than Kiln's own connection. `pg_dump`,
`pg_restore` and `psql` (libpq) don't set groups themselves, so they offer
the hybrid when linked against OpenSSL 3.5. Kiln can't restrict them, so
the `X25519MLKEM768`-only form above is the one way to require it on the
dumps backups make
([Security posture](security-posture.md#require-post-quantum-key-exchange)).

**Managed Postgres** (RDS, Cloud SQL, Neon, Supabase, Fly Postgres and
others) decides its own build and groups. Run `mix kiln.crypto.check` against
it and read the **Postgres** row; if it fails, ask the provider, or
[reach it over a private network](#a-private-network-is-as-good).

### A database proxy that leaves out the middlebox message

TLS 1.3 has an optional message that helps old network equipment. Postgres
itself sends it when it runs on OpenSSL. A proxy in front of Postgres that uses
another TLS library may leave it out, and Kiln's database connection then ends
during the handshake. `mix kiln.crypto.check` reports it on the **Postgres**
row: "accepts x25519mlkem768, but leaves out TLS 1.3's optional
middlebox-compatibility message, which Kiln's Postgres connection waits for".

Tell Kiln not to wait for the message, in your deployment's
`config/project.exs`, and rebuild:

```elixir
if config_env() == :prod do
  config :kiln_cms, KilnCMS.Repo, ssl: [middlebox_comp_mode: false]
end
```

- **Keep the `if`.** Any `ssl` list turns TLS on, and a development Postgres
  usually has none.
- **Nothing else changes.** Kiln adds its own options (`DATABASE_SSL_CACERTFILE`,
  `KILN_CRYPTO_PROFILE`) to this list when it starts. The TLS version, the
  certificate check and the key exchange stay as they are, and
  `DATABASE_SSL=false` still turns TLS off.
- **It works with every server,** whether it sends the message or not.

Then run the check again: the row must read **PASS**.

### A private network is as good

When Postgres is on the same host or
reachable only over a private network you control, as in the default
`docker-compose.prod.yml` setup, no one can record the traffic on the way.
Under `KILN_CRYPTO_PROFILE=pq_required`, an unencrypted database connection
boots with a warning rather than being refused, for this reason. The check
can't tell a private network from a public one, though:

- over a Unix socket, its **Postgres** row reads **SKIPPED**;
- over TCP with `DATABASE_SSL=false`, it reads **FAIL** with "Kiln connects
  without TLS (DATABASE_SSL=false)", whatever the server supports.

That **FAIL** is expected here. Keep the output anyway, and write down why
the link is private beside it. The same goes for an SMTP relay on a private
network with `SMTP_TLS=false`.

## Single sign-on signatures

Signatures are the less urgent half. A forged signature needs a quantum
computer at the moment of the forgery, so nothing recorded today is at risk, and
an ID token is checked within moments of being issued. Some policies still
allow no new signature that is classical only.

For that case, the operator's own OpenID Connect provider can sign its ID tokens
with ML-DSA-65 (FIPS 204, RFC 9964): set `OIDC_ID_TOKEN_ALG=ML-DSA-65` and
follow
[Accept ID tokens signed with ML-DSA-65](sso.md#accept-id-tokens-signed-with-ml-dsa-65).
The default is `RS256`, and a site's own provider is `RS256` only.

It is a separate switch from `KILN_CRYPTO_PROFILE`, which is about key exchange:
neither turns the other on. The connection to the provider still offers the
hybrid and accepts classical key exchange.

## Signatures on published content

A [provenance manifest](provenance.md) says who published a page and what it said,
and is meant to be checked for years. A later quantum computer could undermine that
by forging one for content you never published. Each manifest therefore has an ML-DSA-65 signature beside its RSA one,
from a key Kiln generates or
[one you mount](provenance.md#mount-an-ml-dsa-65-key-of-your-own). A platform admin
can [rotate the generated one](provenance.md#rotate-the-generated-ml-dsa-65-key), and
what the old key signed keeps verifying.

The second signature counts for little until you ask for it, because older content
has RSA alone. Once everything has been fired again,
[require both signatures](provenance.md#require-both-signatures) with
`KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES=true`. It is a separate switch from
`KILN_CRYPTO_PROFILE`: neither turns the other on. The signatures on a document's
history (anchors, checkpoints, versions) stay RSA.

## Running Kiln for health data

A checklist for a site that collects health information, in the order to do
it. Each item names what is done and what is still open in this release.

1. **Run an image that offers the hybrid.** The official image is built on
   Debian trixie (OpenSSL 3.5) from 1.16 on. In the boot log, the `Crypto:`
   line must say `hybrid TLS group x25519mlkem768 offered`. A node that
   can't logs a warning starting "This release offers no post-quantum key
   exchange" ([Security posture](security-posture.md#post-quantum-key-exchange)).
2. **Put the site behind an edge that negotiates `X25519MLKEM768`**
   ([above](#the-edge)), and check it from outside.
3. **Set up Postgres for the hybrid, or reach it over a private network**
   ([above](#postgres)).
4. **Check every link**, then **set `KILN_CRYPTO_PROFILE=pq_required`**.
   Run `mix kiln.crypto.check` (on a release,
   `bin/kiln_cms eval 'KilnCMS.Release.crypto_check()'`) until it ends
   "Every link tested accepts hybrid post-quantum key exchange", or until
   the only failures are links you have put on a private network
   ([above](#postgres)). Then switch the profile on: from then on,
   Postgres, the mail relays, backup destinations on S3, WebDAV or SFTP, and
   webhooks refuse a classical key exchange
   ([Security posture](security-posture.md#require-post-quantum-key-exchange)).
   - The check doesn't test webhooks, S3 or WebDAV backup destinations, or
     a site's own mail relay: ask whoever runs those.
   - The profile doesn't cover rclone: rclone destinations and
     `BACKUP_RCLONE_REMOTE` run the `rclone` program, which negotiates its
     own TLS. Neither does it cover media storage, `MAIL_MODE=direct`, or
     outside services such as single sign-on and AI providers.
5. **Encrypt backups.** Make a key offline and set only its public
   recipient on the server (`BACKUP_ENCRYPTION_RECIPIENT_FILE`), so a
   compromised server can't read old backups. Every new backup is then
   written as an age file to post-quantum recipients (ML-KEM-768 + X25519):
   the in-app dump and media parts, the pre-migrate dump, and
   `scripts/backup.sh` (#3824). Then a copy that leaves the
   server, by rclone or any destination, is ciphertext, which also protects
   it from a recorded transfer whose key exchange is outside the profile.
   Set it only once every node runs 1.18 or later (an older node ignores
   it and writes plaintext), give each host that runs `scripts/backup.sh` `age`
   1.3 or later, and keep two copies of the key, neither on the server. A
   key on the server as well is simpler to run and less safe
   ([Backups](backups.md#encrypting-backups) compares the two). Backups
   taken before stay plaintext: send those only to destinations you control.
6. **Keep health data out of mail and webhooks.** Mail crosses relays whose
   key exchange Kiln can't choose. For a form that collects health data:
   - under **What the email contains** on the form's **Notifications** tab,
     choose **Only a link to the form's entries in Kiln**
     ([steps](forms.md#choose-what-the-notification-contains), #3826). The mail
     then holds no answers and doesn't name the form, only your site. Only an
     administrator of the site can open the link, so check who reads
     **Notify email**. Under `pq_required` this is the default; a form set to
     **The submitted answers** still mails them. Under the default profile,
     `pq_preferred`, a new form mails its answers until you change it. Rely
     on it only once every node runs a release that has the setting: an older
     node ignores it and mails the answers;
   - in an autoresponder, don't use `[field:…]` tokens for health
     questions: each one copies the visitor's answer into the reply, under
     either profile and whatever the notification contains. Its
     subject, its text and `[form-name]` can say as much ("Thanks for your
     HIV clinic intake"), so keep them generic;
   - a webhook subscribed to `form.submitted` receives every submitted
     value, whatever the form's notification contains. Point it only at a
     service you would trust with the data.
   - mail to your team about reviews, publishing, comments and tasks holds
     only a link to Kiln under `pq_required`. Under the default profile, set
     `KILN_WORKFLOW_MAIL_CONTENTS=minimal`: otherwise the document's title is
     in the subject, and the mail quotes the comment or the task's note
     ([what each choice sends](environment-variables.md#what-workflow-and-task-mail-says)).
     Rely on it only once every node runs a release that has the setting;
   - an automation rule's email can hold a title under either profile. In a
     **`send_email`** rule, write both the subject and the body yourself and
     use no `{{…}}` value: each identifies the document or its content type. A
     blank subject or body uses Kiln's own text, which includes the title. The
     rules that email suggestions (`flag_duplicates`, `suggest_tags`,
     `suggest_links`, `suggest_metadata`) always put the title in the subject,
     so set `deliver_as` to `comment` or `task`
     ([Reactions](automation.md#reactions)). A **`newsletter`** rule mails the
     published document itself to subscribers.
7. **Keep push notifications minimal.** Browsers fix how a push is encrypted,
   and that encryption isn't quantum-safe. Under `pq_required` each push says
   only "New notification" and opens the inbox (#3825). Under the default
   profile, set `KILN_PUSH_PAYLOAD=minimal`: otherwise a push names what
   happened and the content type, and a type called "HIV intake" says enough.
   No push holds a title, an excerpt or a link to the document. The push
   service still sees which server sent a push, to which device and when.
8. **Leave federation off.** `KILN_FEDERATION_ENABLED` is off by default;
   federation sends posts to servers chosen by whoever follows the site.
9. **Keep the evidence.** Save the output of the passing
   `mix kiln.crypto.check` run, the edge check, and the `Crypto:` boot log
   line, with the date and the release you ran.

## What this does and doesn't claim

The honest claim is: Kiln offers NIST-standardised hybrid key exchange on
every connection it opens, and can refuse classical key exchange on
Postgres, the mail relays, backup destinations on S3, WebDAV or SFTP, and
webhooks ([the links it leaves on the default](security-posture.md#require-post-quantum-key-exchange)).
It is not a compliance guarantee.

- **It is about key exchange, not signatures.** Most signatures stay classical:
  DKIM, passkeys, federation and the signatures on a document's history, for
  example. Two kinds are post-quantum:
  - The operator's single sign-on ID token, only if you
    [turn it on](#single-sign-on-signatures). It is ML-DSA-65 alone, not paired
    with a classical signature.
  - The ML-DSA-65 signature on a provenance manifest, beside its RSA one. Kiln
    makes it for all content fired once there is a key. By default a manifest
    with RSA alone still counts, so it protects against a forged RSA signature only
    once you [require both](#signatures-on-published-content).
- **HIPAA's Security Rule doesn't require post-quantum cryptography.**
  Transmission security (§164.312(e)) and encryption are judged as
  reasonable and appropriate against current guidance. HHS's proposed
  update to the rule (January 2025) asks about quantum computing as a risk
  to weigh in your risk analysis, and proposes no algorithm.
- **NIST published the standards in August 2024:** ML-KEM (FIPS 203),
  ML-DSA (FIPS 204) and SLH-DSA (FIPS 205).
- **NIST IR 8547** (final, October 2026) deprecates quantum-vulnerable
  public-key algorithms, RSA and elliptic curves included, after 2030 and
  disallows them after 2035.
- **CNSA 2.0**, for US national-security systems, is stricter: ML-KEM-1024
  only, where Kiln uses ML-KEM-768 with X25519. Kiln doesn't aim to meet
  it.
- **FIPS 140-3 validated cryptography** is out of scope. It needs a
  different build (an OpenSSL FIPS provider).

Kiln's own decisions behind this are in
[ADR 0109](decisions/0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md)
(key exchange) and
[ADR 0112](decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md)
(backups).
