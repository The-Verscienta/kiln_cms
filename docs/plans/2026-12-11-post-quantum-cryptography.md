# Plan: post-quantum cryptography in Kiln

**Status: implementation plan.** See the [operator guide](../post-quantum.md) for current release behavior.

Written 2026-12-11, against `main` at 04a6f13a9 (after v1.15.1). Like the other
pages in `docs/plans/`, this is a plan and not a status board. Where it and the
issues disagree, the issues win.

## Summary

**The threat that matters for medical sites is "harvest now, decrypt later".**
Someone records encrypted traffic or copies encrypted backups today and keeps
them until a quantum computer can break the key exchange. Health data stays
sensitive for decades, and HIPAA documentation retention is six years at
minimum. That makes confidentiality the urgent part. Signatures (who signed
something) only fail once such a computer exists, so they come later.

Most of the hard work is already done for us:

- **OTP 29 has it.** On the toolchain Kiln pins (`.tool-versions`: OTP 29.1.1),
  `:crypto` exposes ML-KEM-512/768/1024 (FIPS 203), ML-DSA-44/65/87 (FIPS 204)
  and every SLH-DSA set (FIPS 205). `:ssl` offers the hybrid group
  **`x25519mlkem768` first by default** in TLS 1.3. `:ssh` puts
  **`mlkem768x25519-sha256` first** among its key exchanges. Checked locally on
  2026-12-11, where OTP is linked to OpenSSL 4.1.
- **No Kiln code overrides those defaults.** A grep for `supported_groups`,
  `eccs:` and `ciphers:` in `lib/` and `config/` finds nothing. The direct-MX
  mailer sets only `versions:`. So every TLS connection Kiln *opens* (Postgres,
  S3, webhooks, SMTP, SSO, oEmbed, AI providers) and every SFTP backup should
  already negotiate a hybrid post-quantum key exchange when the other side
  supports one.

**The one thing that probably stops this from being true in production is the
release image.** The Dockerfile builds on `hexpm/elixir:…-debian-bookworm`
(OpenSSL 3.0) and runs on `debian:trixie` (OpenSSL 3.5). OTP's crypto NIF
decides what it supports when it is *compiled*. Built against 3.0 headers, it
leaves out ML-KEM, even though the runtime library could do it. That has to be
checked first (Phase 0). If it is confirmed, moving the builder to trixie turns
on hybrid key exchange for every outbound connection with no application code.

After that, the plan does four things:

1. **Phase 0:** Prove what production actually does, and keep proving it in CI.
2. **Phase 1:** Every link that carries health data uses hybrid key exchange,
   plus an opt-in **strict profile** that refuses links that don't.
3. **Phase 2:** Protect data at rest and data that leaves Kiln, where the key
   exchange is not ours (backups, Web Push, email).
4. **Phase 3:** Move the signatures Kiln owns (provenance) to
   algorithm-agile, dual-signed formats.

Phase 4 is a watch list for the parts other ecosystems control (WebAuthn, SSO,
DKIM, ActivityPub, Web Push, public CA certificates).

Phases 0–2 fit into roughly two minor releases.

## Principles

- **Hybrid, never post-quantum alone.** Every key exchange pairs ML-KEM with a
  classical one (X25519). If either survives, the session is safe. This matches
  what browsers, Cloudflare, OpenSSL 3.5, OpenSSH 10 and OTP ship by default.
- **Key exchange first, signatures second.** A recorded session can be broken
  later. A forged signature needs a quantum computer at the time of the forgery.
- **Write no cryptography.** Only `:crypto`, `:ssl` and `:ssh` (OpenSSL
  underneath). Kiln picks algorithms and labels formats. It does not implement
  them.
- **Symmetric primitives stay.** AES-256-GCM (`KilnCMS.Keys.Vault`),
  HMAC-SHA256 (webhooks, client-key digests, JWT HS256, keyset signing), SHA-256
  and bcrypt keep at least 128-bit security against Grover's algorithm. Nothing
  in this plan replaces them.
- **Algorithm agility over a one-time swap.** Every format Kiln owns that holds
  a signature or a wrapped key gets an algorithm label and a key id, and
  verification accepts a list. The next transition should then be config
  rather than a migration.
- **Additive only.** The default stays "prefer hybrid, fall back to classical".
  Refusing classical connections is opt-in (the strict profile), because a
  strict default would break every operator whose Postgres or SMTP relay can't
  negotiate a hybrid key exchange yet.

## Inventory: where Kiln uses public-key cryptography

Found with `grep` for `:crypto.*`, `:public_key.*` and algorithm names in `lib/`,
`config/` and `sdk/`. The **Risk** column says how a quantum computer hurts:

- **HNDL:** recorded data can be decrypted later.
- **Forge:** signatures can be forged once a quantum computer exists.
- **None:** symmetric only.

| Surface | Today | Who chooses | Risk | Priority |
|---|---|---|---|---|
| Inbound HTTPS (browsers → site/editor) | Terminated at the proxy (Fly, Render, Caddy, nginx, Cloudflare). Bandit listens on plain HTTP | Operator / platform | HNDL | **P0: document + check** |
| Postgres link (Postgrex → DB) | `:ssl`, `verify_peer` (`config/runtime/prod/database.exs`) | Kiln + DB server | HNDL: **all PHI crosses it** | **P0** |
| Outbound HTTPS (Req/Finch/Mint: S3, webhooks, SSO, AI, oEmbed, link checks) | `:ssl` defaults | Kiln + peer | HNDL | **P0** |
| SMTP (gen_smtp STARTTLS, direct MX) | `:ssl`, TLS 1.2/1.3 (`lib/kiln_cms/mailer/direct_mx.ex:89`) | Kiln + relay | HNDL: form notifications may carry PHI | P1 |
| SFTP backups (`:ssh`, `:ssh_sftp`) | OTP ssh defaults, ML-KEM kex first | Kiln + server | HNDL: **full DB dumps** | **P0** |
| Backup artifacts at rest (rclone / local / SFTP) | Not encrypted by Kiln; the operator may use an rclone `crypt` remote | Operator | HNDL if the storage leaks | **P1** |
| Vault (`KilnCMS.Keys.Vault`) | AES-256-GCM, key from `secret_key_base` | Kiln | None | — |
| Session cookies, `Phoenix.Token`, AshAuth JWTs | HMAC / AES under `secret_key_base` | Kiln | None | — |
| Web Push payloads (`lib/kiln_cms/push/encryption.ex`) | RFC 8291: ECDH P-256 + aes128gcm | Browser vendors (fixed by spec) | HNDL on payload contents | P1: minimise payloads |
| VAPID (`lib/kiln_cms/push/vapid.ex`) | ES256 | Spec | Forge | P4 |
| Provenance manifests (`lib/kiln_cms/provenance/signer.ex`) | RSA-2048 PKCS#1 v1.5, `alg: rsa-sha256` | **Kiln** | Forge; long-lived artifacts | **P3** |
| DKIM (`KilnCMS.Keys`, RSA-2048) | RSA | Email ecosystem | Forge (short-lived) | P4 |
| ActivityPub HTTP signatures (`lib/kiln_cms/federation/http_signature.ex`) | RSA-SHA256 | Fediverse | Forge | P4 |
| WebAuthn / passkeys (`wax`) | ES256/RS256 COSE | Authenticators | Forge (live attack only) | P4 |
| SSO (OIDC via Assent) | RS256; the operator's provider may use ML-DSA-65 instead ([#4002](https://github.com/The-Verscienta/kiln_cms/issues/4002)) | IdP | Forge | P4 |
| SFTP host-key pinning (`…/sftp/host_key.ex`) | Ed25519/ECDSA/RSA | Server | Forge (live MITM only) | P4 |
| Release image / Hex packages | Hex package signing, container digests | Hex / registry | Forge | P4 |

## Phase 0: know what production does (1–2 weeks, one PR + one ADR)

**0.1 Check the release image.** Build the image and run:

```bash
docker run --rm --entrypoint /app/bin/kiln_cms kiln_cms:local eval ':crypto.supports(:kems) |> IO.inspect(); :ssl.groups(:default) |> IO.inspect(); :crypto.info_lib() |> IO.inspect()'
```

If `:kems` is empty, or `x25519mlkem768` is missing from the groups, the
bookworm builder is the cause.

**0.2 Align builder and runner on trixie.** Set `DEBIAN_VERSION` to the trixie
`hexpm/elixir` tag for 1.20.4 / OTP 29.1.1. Check builds.hex.pm and Docker Hub
first, as `.tool-versions` says. This also removes a builder/runner OpenSSL
mismatch that exists today regardless of this plan. Because it changes what
production runs, it ships in its own PR and in a release, per `.tool-versions`.

**0.3 `KilnCMS.Crypto.Capabilities`.** A small module that reports, at runtime:

- the OpenSSL version;
- whether ML-KEM, ML-DSA and SLH-DSA are available;
- the default TLS groups and SSH key exchanges;
- the active crypto profile (Phase 1).

It makes no network calls, so it honours ADR 0102: a monitoring read never
makes an outbound request. It is shown on the platform admin's security
posture page and logged once at boot.

**0.4 CI guard.** A test that asserts `:mlkem768 in :crypto.supports(:kems)`
and `:x25519mlkem768 in :ssl.groups(:default)`. Also a step in the
release-image job that runs the same `eval` against the built image, so a
future toolchain or base-image change cannot silently drop PQC. Mutation-test
it: break the builder tag and watch it go red.

**0.5 ADR.** Recorded as [ADR 0109](../decisions/0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md). It records these decisions:

- hybrid only;
- key exchange first;
- `:crypto`/`:ssl`/`:ssh` only;
- symmetric primitives stay;
- the strict profile is opt-in.

**0.6 `mix kiln.crypto.check` (and a release command).** Run from an operator's
shell, never from a page. It does three things:

- **Inbound check.** Connects to `PHX_HOST:443` offering *only*
  `x25519mlkem768` and reports whether the edge accepts it.
- **Postgres check.** Does the same against the Postgres host.
- **SMTP and SFTP checks.** Do the same for the configured relay and each SFTP
  destination. For SFTP it restricts the key exchanges to
  `mlkem768x25519-sha256`.

The output is a pass/fail table plus a fix for each failure. This is the tool
an operator of a medical site runs before going live.

## Phase 1: hybrid key exchange on every PHI link (2–4 weeks)

**1.1 One place for client TLS options.** Add `KilnCMS.Crypto.TLS.client_opts/1`.
Thread it through every outbound connection:

- the Finch pools behind Req;
- Postgrex `ssl:`;
- the gen_smtp `tls_options`;
- the S3 client.

In the default profile it adds nothing and leaves OTP's defaults alone.

**1.2 Strict profile: `KILN_CRYPTO_PROFILE=pq_required`** (default
`pq_preferred`). When on:

- TLS 1.3 only. Hybrid groups exist only in 1.3; TLS 1.2 has no hybrid key
  exchange.
- `supported_groups: [:x25519mlkem768]`, so a peer that cannot do hybrid fails
  the handshake.
- SSH key exchanges limited to `mlkem768x25519-sha256`.
- **Boot refuses** if the runtime lacks ML-KEM (Capabilities, 0.3). A strict
  profile that silently runs classical is worse than none.
- What fails closed:
  - **Postgres:** the node does not start.
  - **Backups and SFTP:** the run fails and the operator gets a notice.
  - **Webhooks:** delivery fails and counts toward auto-disable, which already
    sends an alert (#3056).
  - **Outbound mail:** refused, with a logged reason.
- What stays `pq_preferred`, because the peer is outside the operator's
  control: AI providers, oEmbed, link checks. The page says this plainly.

Kiln can only fail closed on links it opens. The inbound edge is outside its
control, so the strict profile checks it only through `mix kiln.crypto.check`.

**1.3 Edge guidance in `docs/post-quantum.md`**, one section per supported
platform. Mark each "verify" until someone checks it on a live deploy:

- **Cloudflare:** hybrid by default.
- **Caddy / Go ≥ 1.24:** hybrid by default.
- **nginx / HAProxy on OpenSSL ≥ 3.5:** hybrid by default; check
  `ssl_ecdh_curve` isn't pinned.
- **Fly and Render proxies:** state what the check reports.

**1.4 Postgres guidance.** The server must be built against OpenSSL ≥ 3.5, and
its group setting must include `X25519MLKEM768`. On PG 18 that is `ssl_groups`.
Check the default on your version, since it may list only classical groups.
Managed providers differ, and the check tool reports what yours negotiates. A
private network or Unix socket between app and DB is an equally good answer;
say so.

**1.5 Tests.**

- A local `:ssl` server limited to `[:x25519mlkem768]`: the default and strict
  client options both connect.
- A server limited to `[:x25519]`: the default profile connects, the strict
  profile refuses with the expected error.
- The same for `:ssh` key exchange against an in-test `:ssh.daemon`.

## Phase 2: data at rest and data that leaves Kiln (3–5 weeks)

**2.1 Encrypt backup artifacts.** The highest-value item after transport,
because a database dump is the whole PHI set in one file.

> **Update (2026-12-13, #2224/#3824):** the format is age, as
> [ADR 0112](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md)
> decides. There is no symmetric AES-256-GCM mode.
> `BACKUP_ENCRYPTION_KEY` is an age post-quantum identity
> (`AGE-SECRET-KEY-PQ-1…`), and `BACKUP_ENCRYPTION_RECIPIENT` is one or more
> `age1pq1…` recipients. The sketch below is kept as the plan was written.

The two modes as first sketched:

- **Symmetric (simplest, quantum-safe).** `BACKUP_ENCRYPTION_KEY` or
  `_FILE`, a 256-bit key that encrypts each artifact with AES-256-GCM, chunked
  for streaming. Restore needs the key.
- **Recipient-based (hybrid KEM).** The node holds only a *public* key, so a
  compromised node cannot read old backups. Kiln makes a random data key,
  wraps it with **ML-KEM-768 + X25519** (both shared secrets go through HKDF,
  as in X-Wing), and encrypts the artifact with AES-256-GCM. The header records
  the algorithm ids and the recipient key id.
  - First check whether `age` with post-quantum hybrid recipients is mature
    enough to use as the format instead of our own. An existing,
    independently implemented format beats ours for restoring without Kiln.

Either way: `restore.sh` and the backup CLI learn to decrypt, verification
decrypts and checks the dump, and existing unencrypted chains keep restoring.
Pre-migrate backups (ADR 0098) and pre-operation backups (ADR 0099) are
included.

**2.2 Web Push: data-minimal payloads.** RFC 8291 key agreement is P-256 and
fixed by browsers, so the protection here is to send nothing worth decrypting.
Audit what Kiln pushes. Add a `push_payload: :minimal` setting, on by default
under the strict profile. In that mode the payload is only an id and a generic
title, and the client fetches the detail over TLS.

*As built (#3825):* `KILN_PUSH_PAYLOAD=minimal`, with no id and no fetch.
Kiln's pushes never held an id, so adding one would disclose more, and
fetching the detail would put it back on the lock screen. The notification
opens the inbox instead.

**2.3 Email: no PHI in notification bodies.** Form-submission notifications
and similar mail travel through relays Kiln does not control. Add a
per-form or site-wide "notify without contents" option ("New submission —
view it in Kiln"), on by default under the strict profile.

*As built:* a choice on each form (#3826), and `KILN_WORKFLOW_MAIL_CONTENTS`
for the whole installation's review, publishing, comment and task mail.
Automation rules' email is left to the administrator who writes the rule.

**2.4 `SECRET_KEY_BASE` strength.** The vault, cookies and tokens are only as
strong as this secret. Warn at boot if it has less than 256 bits of entropy
(for example, it is shorter than 64 characters or was obviously not random).
Document rotation (`docs/secrets-rotation.md` already covers the mechanics).

## Phase 3: signatures Kiln owns (next quarter, 2–3 PRs)

**3.1 Make `KilnCMS.Keys` algorithm-agnostic.** Today it holds RSA-only helpers
(`generate_key({:rsa, 2048, …})`, `rsa_private_key/1`). Add typed keys:
`{:rsa, …}`, `{:mldsa65, …}` and later `{:slhdsa, …}`. Add generation via
`:crypto.generate_key(:mldsa65, …)` and PEM/PKCS#8 encoding. The OID handling
must follow the IETF LAMPS documents for ML-DSA in X.509, not ad-hoc bytes.

Built as `KilnCMS.Keys.Signing` (#3828). OTP writes the standard forms itself, so
Kiln has no key encoding of its own. Deriving a public key from the seed needs OTP
29.2. Provenance manifests are what it signs (3.2). DKIM and federation stay RSA only.

**3.2 Dual-signed provenance manifests.** A manifest gains an ML-DSA-65
signature beside its RSA one. Manifests are meant to be checked years later, so
this is the one signature surface worth moving before a quantum computer exists.

- Old verifiers keep working on the RSA signature.
- The canonicalisation (`provenance/canonical.ex`) is unchanged.
- Shape settled 2026-12-24: `signature` stays the RSA one that old verifiers read,
  and the ML-DSA one goes inside it, under `additional`. Every verifier drops
  `signature` before it checks the rest, so old ones still pass. A signed
  `signed_with` list names each algorithm and its key, so a removed signature
  or a swapped key id is noticed.
- A manifest is verified when its ML-DSA signature is valid and its RSA one is
  valid or by a revoked key. An RSA key id the instance has never held doesn't
  pass: anyone can write one, while a revocation is the operator's own statement.
  RSA alone is enough only when `signed_with` doesn't name ML-DSA or the runtime
  can't check ML-DSA, and never with both signatures required. A signature
  that fails against a key Kiln holds is always tampering.
- ML-DSA keys are published in their own list, `additional_keys`. Every entry in
  `keys` has always been RSA, and some tools fail on any other kind.

*Built (#3829, first part):* storing, publishing and verifying.
[provenance.md](../provenance.md#manifests-with-two-signatures) describes it.

- `KilnCMS.Provenance.SigningKey`, a table for ML-DSA-65 keys, and
  `KilnCMS.Provenance.StoredKeys`, which checks a row before it is trusted.
- `additional_keys` on `/api/provenance/public-key`. The two retired-key lists
  take ML-DSA-65 public keys, and revocation covers them.
- `KilnCMS.Provenance.Verdict`, the rules above, and `signatures` on the two
  verify endpoints.
- `published_artifacts.manifest_key_ids`, so the coverage count doesn't read
  every manifest.

*Built (#3829, second part):* generating, signing and requiring both.

- **Generation:** a key at `/setup`, and one for existing installs through a
  background job about ten minutes after boot. A key of the operator's own can be
  mounted with `KILN_PROVENANCE_ML_DSA_KEY_FILE`, and is then the only one that
  signs. A key that exists is never replaced by itself.
- **Signing:** `signed_with` and the ML-DSA signature on each fire
  (`KilnCMS.Provenance.MlDsaKey`). The stored private half has to derive the
  sealed public key. With no usable key the manifest has RSA alone and says so.
- **Staging:** a new key for the clone after the scrub, which deletes
  production's.
- **Requiring both:** `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES`, off by default,
  and `both_signed` in the coverage count, which says when it is safe to turn on.
  `required_signatures` on `/api/provenance/public-key` tells outside verifiers.

*Built (#3829, third part):* rotating the generated ML-DSA key. See 3.3.

*Settled:* when RSA alone stops being enough. It does when the operator says so,
after a full re-fire, and not by a date or by itself. See question 5 under
[Open questions](#open-questions-for-the-owner). History anchors, checkpoints and
version signatures stay RSA only, whatever the setting.

**3.3 Key rotation and revocation for provenance keys.** A `kid` on every
signature, a published key history, and a "retire" that keeps old public keys
verifiable.

*Built.* Key ids, the published lists and revocation came before this plan. The
generated ML-DSA-65 key can now be replaced
([provenance.md](../provenance.md#rotate-the-generated-ml-dsa-65-key)):

- **Rotate** makes a new key, retires the old one and erases its private half, in
  one transaction with its entry in the instance security log. From the console's
  Content signing page, or from a shell on the server.
- **Retired keys keep verifying.** Rotating revokes nothing and never vouches again
  for a row that failed its check.
- **Forget** deletes a retired key that no configured secret opens, and no other.

The generated RSA key still has no rotate action: history anchors and version
signatures rest on it, and they can't be signed again. Mounting a key takes its place.

**3.4 SFTP host keys.** Accept new host-key types when OTP and OpenSSH have one in
common. Host-key pinning only needs to resist a live attacker.

*Checked 2026-12-25: nothing to build yet.* OTP 29.2 and OpenSSH both have
post-quantum host keys now, but not the same ones:

- **OTP** has ML-DSA alone (`ssh-mldsa-44`, `-65` and `-87`), turned off by default
  because the SSH specification is still a draft.
- **OpenSSH** has only ML-DSA paired with a classical key (`ssh-mldsa44-ed25519`, on
  by default in recent releases, and `ssh-mldsa87-p384` in its development branch).

Trusting OTP's types would therefore not work with an OpenSSH server. It would also
tie a pinned key to names that may still change. Build this when OTP supports a type
that OpenSSH offers.

## Phase 4: watch list (ecosystem-dependent)

Check these each release during `release-docs`. Act when the dependency
ships support, not before.

Updated 2026-12-22: single sign-on is the first row to move, for the operator's
provider only. ML-DSA in signed tokens is a published standard (RFC 9964), and
Assent takes a JWT adapter, so support in Assent itself wasn't needed. Accepting
"what the JWKS offers" wouldn't have been enough: Assent compares each token with
one expected algorithm, so the operator has to name it.

| Surface | Waiting on | Kiln action when it lands |
|---|---|---|
| WebAuthn | ML-DSA COSE algorithms (IANA/IETF COSE) in authenticators and `wax` | Add the algorithms to the allowed list in `KilnCMS.Accounts.WebAuthn` |
| Operator SSO (`OIDC_*`) | More providers that sign with ML-DSA-65. A full sign-in from a release image passed on 2026-12-23 ([#4002](https://github.com/The-Verscienta/kiln_cms/issues/4002)) | Built: `OIDC_ID_TOKEN_ALG=ML-DSA-65` ([sso.md](../sso.md#accept-id-tokens-signed-with-ml-dsa-65)). Next, drop the `KilnCMS.Accounts.OperatorSso` transformer once ash_authentication accepts the algorithm's name |
| SFTP host keys | OTP and OpenSSH sharing a post-quantum host key type (3.4) | Add the type to `KilnCMS.Backups.Destination.Sftp.HostKey` |
| Site SSO (`/editor/site-sso`) | A site that needs it | Offer the same choice per site. `KilnCMS.Accounts.SiteSso` calls Assent directly and is `RS256` only today |
| Hybrid ID token signatures | The IETF JOSE composite signature draft becoming final | Accept it beside ML-DSA-65 ([ADR 0109](../decisions/0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md), amendment of 2026-12-22) |
| DKIM | An IETF post-quantum DKIM algorithm | A new `KilnCMS.Keys` type + DNS record helper |
| ActivityPub | RFC 9421 adoption, then PQ algorithms in the fediverse | Medical sites will usually leave federation off. Document that |
| Web Push / VAPID | A new RFC 8291 successor | Swap in `push/encryption.ex` |
| Public TLS certificates | CA/Browser Forum PQ certificates or Merkle Tree Certificates | Operator/edge concern. Update `docs/post-quantum.md` |
| Hex packages, container images | Hex / Sigstore PQ signing | Adopt in the release workflow |

## Medical sites: what an operator gets

`docs/post-quantum.md` gets a "Running Kiln for health data" checklist:

1. Run a release image built on trixie (Phase 0.2).
2. Set `KILN_CRYPTO_PROFILE=pq_required`.
3. Put the site behind an edge that negotiates `X25519MLKEM768`.
4. Configure Postgres for hybrid groups, or reach it over a private network.
5. Set a backup encryption key or recipient (2.1).
6. Turn federation off, and keep push and notification payloads minimal.
7. Run `mix kiln.crypto.check` and keep its output as evidence.

**Compliance framing.** Be careful with wording here. HIPAA's Security Rule
does not mention post-quantum cryptography. Transmission security
(§164.312(e)) and encryption at rest are judged as "reasonable and
appropriate" against current NIST guidance (SP 800-66r2, SP 800-52r2).

The plan cites the timelines without overstating them:

- NIST published FIPS 203/204/205 in August 2024.
- NIST IR 8547 (draft) deprecates RSA/ECC key establishment after 2030 and
  disallows it after 2035.
- CNSA 2.0 sets similar dates for national-security systems.

The honest claim is: "Kiln uses NIST-standardised hybrid key exchange wherever
it controls the connection, and can refuse connections that don't." It is not
a compliance guarantee. If an operator needs **FIPS 140-3 validated** modules,
that is a separate build (an OpenSSL FIPS provider), and it is out of scope
here.

## Risks

- **Bigger handshakes.** A hybrid key share adds about 1.2 KB to the
  ClientHello, so it no longer fits one packet. A few middleboxes and old
  servers mishandle that. In the default profile, OTP falls back through
  HelloRetryRequest. In the strict profile, the connection fails and the error
  message must point at the check tool.
- **Base image moves.** OpenSSL 3.0→3.5 can change other defaults, such as
  disabled legacy algorithms. Run the full suite plus E2E on the new image
  before release. Anything that relied on SHA-1 or legacy renegotiation shows
  up here.
- **OTP behaviour drift.** These defaults belong to OTP, not Kiln. The Phase 0.4
  CI guard is what keeps them from changing silently on a toolchain bump.
- **A home-grown backup format.** Our own hybrid wrapping (2.1) is the one place
  where Kiln combines primitives itself. It needs a written spec, test vectors,
  a critic and code-review pass, and an outside reviewer if the budget allows.
  This is why `age` gets evaluated first.
- **Performance.** ML-KEM is faster than X25519+ECDSA on the server side. ML-DSA
  signatures are about 3.3 KB, which matters only for provenance manifest size.
  Measure, don't assume.

## Proposed issues

| # | Issue | Size | Phase | Target |
|---|---|---|---|---|
| 1 ([#3817](https://github.com/The-Verscienta/kiln_cms/issues/3817)) | Release image: build on trixie; assert ML-KEM in the image (0.1, 0.2, 0.4) | S | 0 | 1.16 |
| 2 ([#3818](https://github.com/The-Verscienta/kiln_cms/issues/3818)) | `KilnCMS.Crypto.Capabilities` + posture page + boot log (0.3) | S | 0 | 1.16 |
| 3 ([#3819](https://github.com/The-Verscienta/kiln_cms/issues/3819)) | ADR: post-quantum posture (0.5) | S | 0 | 1.16 |
| 4 ([#3820](https://github.com/The-Verscienta/kiln_cms/issues/3820)) | `mix kiln.crypto.check` + release command (0.6) | M | 0 | 1.16 |
| 5 ([#3821](https://github.com/The-Verscienta/kiln_cms/issues/3821)) | `KilnCMS.Crypto.TLS.client_opts/1` threaded through Finch/Postgrex/SMTP/S3/SSH (1.1) | M | 1 | 1.16 |
| 6 ([#3822](https://github.com/The-Verscienta/kiln_cms/issues/3822)) | `KILN_CRYPTO_PROFILE=pq_required` with fail-closed behaviour + tests (1.2, 1.5) | M | 1 | 1.17 |
| 7 ([#3823](https://github.com/The-Verscienta/kiln_cms/issues/3823)) | `docs/post-quantum.md`: edge, Postgres and medical checklist (1.3, 1.4) | S | 1 | 1.16 |
| 8 ([#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824)) | Encrypted backup artifacts: symmetric mode, then recipient (hybrid KEM) mode (2.1) | L (2 PRs) | 2 | 1.17 |
| 9 ([#3825](https://github.com/The-Verscienta/kiln_cms/issues/3825)) | Web Push minimal payloads (2.2) | S | 2 | 1.17 |
| 10 ([#3826](https://github.com/The-Verscienta/kiln_cms/issues/3826)) | Notification mail without submission contents (2.3) | S | 2 | 1.17 |
| 11 ([#3827](https://github.com/The-Verscienta/kiln_cms/issues/3827)) | `SECRET_KEY_BASE` entropy warning (2.4) | XS | 2 | 1.16 |
| 12 ([#3828](https://github.com/The-Verscienta/kiln_cms/issues/3828)) | Algorithm-agnostic `KilnCMS.Keys` + ML-DSA keys (3.1) | M | 3 | 1.18 |
| 13 ([#3829](https://github.com/The-Verscienta/kiln_cms/issues/3829)) | Dual-signed provenance manifests + key rotation (3.2, 3.3) | M | 3 | 1.18 |

Filed 2026-12-11 under the "Operations & hardening" milestone. Issues 1, 2 and 11
are independent. Issue 4 depends on 2, and issue 6 depends
on 5. Issue 8 can run alongside Phase 1.

## Open questions for the owner

1. **Should the strict profile become the default in a future major?** The
   plan says opt-in for 1.x.
2. **Is FIPS 140-3 validation a requirement for any medical customer?** That
   changes the build (OpenSSL FIPS provider) more than anything above.
3. **Backup encryption: symmetric key, recipient key, or both in the first
   release?** Recipient mode is the stronger story (a stolen node can't read
   history) but it is the larger, riskier build.
4. **Which hosting platforms do medical customers actually use?** Phase 1.3
   should verify those first.
5. **From when does an RSA signature alone stop counting?** *Settled
   2026-12-25:* when the operator turns on
   `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES`, which is off by default. A manifest
   without an ML-DSA signature is then `unverifiable`, never `tampered`, because
   honest older ones look the same. A rule tied to a date would have been
   guesswork for installs that upgrade at different times, and the claimed date is
   part of what a forger writes
   ([ADR 0109](../decisions/0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md),
   amendment of 2026-12-25).
