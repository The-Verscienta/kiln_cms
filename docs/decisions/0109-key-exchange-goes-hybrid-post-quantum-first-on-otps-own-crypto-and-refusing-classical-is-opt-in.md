# 0109. Key exchange goes hybrid post-quantum first, on OTP's own crypto, and refusing classical is opt-in

- **Status** — accepted (2026-12-12); amended 2026-12-22 by
  [#4002](https://github.com/The-Verscienta/kiln_cms/issues/4002) (operator
  single sign-on may accept ID tokens signed with ML-DSA-65, see "Amendment
  (2026-12-22, #4002)"); amended 2026-12-25 by
  [#3829](https://github.com/The-Verscienta/kiln_cms/issues/3829) (provenance
  manifests have two signatures, and requiring both is opt-in, see "Amendment
  (2026-12-25, #3829)").
- **References** — [#3819](https://github.com/The-Verscienta/kiln_cms/issues/3819),
  which asked for this record; the plan behind it,
  [docs/plans/2026-12-11-post-quantum-cryptography.md](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/plans/2026-12-11-post-quantum-cryptography.md)
  ([#3830](https://github.com/The-Verscienta/kiln_cms/pull/3830)); its first
  changes, [#3817](https://github.com/The-Verscienta/kiln_cms/issues/3817)
  (the release image, [#3832](https://github.com/The-Verscienta/kiln_cms/pull/3832))
  and [#3818](https://github.com/The-Verscienta/kiln_cms/issues/3818)
  (`KilnCMS.Crypto.Capabilities` and the `core.post_quantum` posture check,
  [#3833](https://github.com/The-Verscienta/kiln_cms/pull/3833)); the strict
  profile this record keeps opt-in,
  [#3822](https://github.com/The-Verscienta/kiln_cms/issues/3822).
- **Changelog** — none of its own. The changes it argues carry their entries.

## The problem

A quantum computer able to run Shor's algorithm breaks RSA and elliptic-curve
cryptography: the key exchanges that protect every TLS and SSH session, and
the signatures that prove who wrote something. It breaks them in two
different ways:

- **Key exchange fails retroactively.** Someone who records an encrypted
  session today can decrypt it once such a computer exists ("harvest now,
  decrypt later"). The data is exposed for as long as it stays sensitive.
  Kiln serves sites that hold health records, which stay sensitive for
  decades, and HIPAA documentation retention alone is six years.
- **Signatures fail only from then on.** A forgery needs the computer at the
  time of the forgery. A signature made and checked today is not weakened by
  a computer built later, unless the signature itself must still be trusted
  then.

NIST standardised the replacements in August 2024: ML-KEM (FIPS 203) for key
exchange, ML-DSA (FIPS 204) and SLH-DSA (FIPS 205) for signatures. OTP 29,
the toolchain `.tool-versions` pins, offers ML-KEM, ML-DSA and SLH-DSA in
`:crypto`. When its crypto NIF is compiled against OpenSSL 3.5 or later, it
also offers the hybrid TLS group `x25519mlkem768` first among `:ssl`'s
default groups, and the hybrid `mlkem768x25519-sha256` first among `:ssh`'s
default key exchanges. No Kiln code passes its own groups or key exchanges,
so those defaults are what every connection Kiln opens uses. That covers
Postgres, object storage, webhooks, SMTP, single sign-on and SFTP backups.

Several questions follow, and each has an obvious answer that is wrong for
Kiln.

## Decision

1. **Hybrid, never post-quantum alone.** Every post-quantum key exchange
   Kiln offers pairs ML-KEM-768 with X25519. A session is safe if either
   holds. ML-KEM is new: implementations are young, and a break in the
   scheme or an implementation would otherwise leave the session with no
   protection at all. This matches what browsers, Cloudflare, OpenSSL 3.5,
   OpenSSH 10 and OTP ship by default.

2. **Key exchange first, signatures later.** Work goes in the order the
   threat arrives: confidentiality on every link that carries site data
   (Phase 1 of the plan), then data at rest and data that leaves Kiln over
   channels it doesn't control (backups, Web Push payloads, notification
   mail; Phase 2), and only then signatures (Phase 3). The one signature
   surface that moves early is provenance manifests
   (`KilnCMS.Provenance.Signer`), because they are meant to be checked years
   after they are made. WebAuthn, SSO tokens, DKIM, ActivityPub and VAPID
   signatures are short-lived or checked live. Each is also fixed by an
   outside standard, so Kiln moves them when that standard does.

3. **OTP's own crypto only: `:crypto`, `:ssl`, `:ssh`.** Kiln chooses
   algorithms, sets options and labels its formats. It does not implement a
   primitive, and it does not add a NIF or a library for one. OTP's crypto
   is OpenSSL underneath, which is reviewed, maintained, and the same
   library the rest of the stack (Postgres, the proxy, `curl`) uses. Where
   Kiln has to combine primitives itself, as a hybrid-encrypted backup
   format would (#3824), it first looks for an existing, independently
   implemented format such as `age`.

4. **The build is part of the control, and is checked as one.** What OTP's
   crypto supports is fixed when it is compiled. The release image was built
   on bookworm's OpenSSL 3.0, so it shipped without ML-KEM. That went
   unnoticed because nothing failed: every connection fell back to classical
   key exchange. So the capability is asserted where it is made and reported
   where it runs:
   - the image build fails without it (#3817);
   - each boot logs it, and a production node without it warns (#3818);
   - the posture page shows it as `core.post_quantum` (#3818).

5. **Symmetric primitives stay.** Grover's algorithm only halves the
   effective strength of symmetric keys and hashes. AES-256-GCM
   (`KilnCMS.Keys.Vault`, the session cookie), HMAC-SHA256 (webhook
   signatures, client-key digests, AshAuthentication's JWTs, keyset
   signing), SHA-256 and bcrypt keep at least 128-bit security against it.
   None of them is replaced. What they depend on is the entropy of the
   secret they derive from, `SECRET_KEY_BASE`, which #3827 warns about.

6. **Prefer hybrid, fall back to classical, by default. Refusing classical
   is opt-in.** In 1.x the default stays OTP's: offer the hybrid first, and
   accept a classical key exchange when the other side can't do better.
   `KILN_CRYPTO_PROFILE=pq_required` (#3822) refuses classical-only links
   that Kiln opens, and fails closed on the ones that carry site data. It is
   for operators who have checked that their database, mail relay and
   backup servers support the hybrid, which `mix kiln.crypto.check` (#3820)
   lets them check.

## Rejected

- **Post-quantum-only key exchange (ML-KEM without X25519).** It gives up
  the protection that is proven today in exchange for one that is only
  standardised, and almost nothing on the other end of Kiln's connections
  accepts it.
- **Signatures first, or everything at once.** Moving signatures early
  spends effort against a threat that cannot act retroactively, while the
  one that can (recorded traffic) stays open. Most of Kiln's signatures are
  also fixed by outside standards that have not moved yet.
- **A post-quantum library or NIF of our own** (liboqs bindings, a Rust NIF,
  a pure-Elixir ML-KEM). It would duplicate what OTP 29 already ships, and
  add a native build and a supply-chain risk. Its review burden would fall
  on a CMS team rather than on OpenSSL's maintainers.
- **Turning the strict profile on by default in 1.x.** Many managed
  Postgres services, SMTP relays and SFTP servers can't negotiate a hybrid
  key exchange yet. With the strict profile on by default, an upgrade would
  stop those installations from booting, sending mail or backing up, for a
  protection their peers can't provide. Whether 2.0 changes the default is
  left open; the plan's first open question records it.
- **Replacing AES-256, HMAC-SHA256 or bcrypt with "quantum-safe"
  alternatives.** There is nothing to fix there, and a migration of every
  stored ciphertext and token would be pure risk.
- **Trusting the toolchain defaults without a check.** That is how the
  release image shipped without ML-KEM. A default that can silently
  disappear on a base-image or toolchain change has to be asserted.

## Consequences

- A connection only uses a hybrid key exchange when the other side supports
  it. In the default profile a classical peer still gets a classical
  session, and the posture check reports what this node *offers*, not what
  any one connection negotiated.
- Inbound HTTPS is decided by whatever terminates TLS in front of Kiln (a
  proxy, a load balancer, a CDN). Kiln can't enforce it. It can document it
  and test it from outside, with `mix kiln.crypto.check`.
- A toolchain or base-image change that drops ML-KEM fails the image build.
  Changing the builder's Debian suite or OpenSSL is now a security-relevant
  change, not only a compatibility one.
- Hybrid key shares add about 1.2 KB to a TLS ClientHello. A peer or
  middlebox that mishandles a ClientHello split across two packets falls
  back through a HelloRetryRequest in the default profile. Under the strict
  profile it fails, and the error points at `mix kiln.crypto.check`.
- FIPS 140-3 validated cryptography is a separate requirement, met by a
  build with OpenSSL's FIPS provider. Nothing in this record provides or
  rules it out.

## Amendment (2026-12-22, #4002): operator single sign-on may expect ML-DSA-65

Decision 2 leaves single sign-on tokens until their outside standard moves. It
has: RFC 9964 defines ML-DSA keys and signatures for signed tokens. Assent, the
sign-in library, doesn't know the algorithm but accepts a JWT adapter, and OTP's
`:crypto` verifies the signature, so nothing here breaks decision 3. An operator
whose policy allows no new classical-only signature can now set
`OIDC_ID_TOKEN_ALG=ML-DSA-65`. `RS256` stays the default. The rest of decision
2's list still waits.

- **One algorithm, named by the operator.** Not a list, and never the token's own
  choice. If both were accepted, a forger who can break RSA would use RSA, and
  the setting would protect nothing. The cost is a cutover with no overlap.
- **ML-DSA-65 alone, though decision 1 says "never post-quantum alone".** That
  rule is about key exchange, where a later break exposes sessions recorded
  today. An ID token lives for minutes, is checked live, reaches Kiln over TLS
  from the provider's token endpoint, and is used only where an operator opted
  in. If ML-DSA is broken, the operator changes the setting, and no past sign-in
  is exposed.
- **Not hybrid yet.** The format for a composite signature in signed tokens is
  still an IETF draft. Revisit this when it is final.
- **No fallback, and checked as part of the build (decision 4).** The image build
  fails without ML-DSA-65. A node told to expect it that can't verify it refuses
  to start rather than going back to `RS256`. That check runs when the
  application starts and not in the runtime config, so migrations and a restore
  still run on such a node.
- **Per-site providers are not included.** They stay `RS256` only. Nothing in the
  reasoning rules them out; no site has asked.

## Amendment (2026-12-25, #3829): manifests have two signatures, and requiring both is opt-in

Decision 2 moves provenance manifests first among the signatures. A manifest now
has an ML-DSA-65 signature beside its RSA one, made with OTP's `:crypto`
(decision 3), and names both in a signed list. What was left to decide is when an
RSA signature alone stops counting. Until it does, someone who can forge RSA only
has to leave the second signature out.

- **The operator decides, with a setting that is off by default.** Every manifest
  made before this has RSA alone. Refusing those by default would make an honest
  archive unverifiable on upgrade.
  `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES=true` is for an install that has fired
  its content again, and `mix kiln.provenance.coverage` says when that is done.
  This is decision 6 applied to signatures: prefer both, refuse classical on
  request.
- **Not a date.** A rule such as "signed after this day needs both" would rest on
  a date inside the manifest, which a forger writes too.
- **An RSA-only manifest is then `unverifiable`, not `tampered`.** Honest older
  ones look exactly the same.
- **Both signatures have to be right, with one exception.** A valid ML-DSA-65
  signature is enough beside an RSA key the operator has revoked. That is the way
  on if RSA breaks, and the operator chose it. A key id the instance has never held
  is no such choice, so it doesn't pass. With RSA revoked, those manifests rest on
  ML-DSA-65 alone, which decision 1 avoids for key exchange. A signature doesn't
  expose recorded data if the scheme fails later, and the content can be signed
  again.
- **No key never means no page.** Without a usable ML-DSA-65 key the manifest has
  RSA alone and says so. A generated key that exists is never replaced on its own,
  because that would strand what it signed.
- **History stays RSA.** Anchors, checkpoints and version signatures ignore the
  setting. They can't be made again, so a second signature there needs a design of
  its own.
