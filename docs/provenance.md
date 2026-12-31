# Cryptographically signed / provenance-verified content

Prove that a piece of content **came from us, unaltered, at version N, disclosed
as human/AI** — a novel trust story for the AI-slop era and for regulated
content ([#340](https://github.com/The-Verscienta/kiln_cms/issues/340); part of
the differentiator cluster, see `docs/differentiator-opportunities.md` #4).

Kiln already fires each published document into **immutable, pre-serialized
artifacts** and already ships an **RSA signing key** (the DKIM key). Provenance
combines the two: a signed hash of the fired artifact bound to a claim about who
signed it and how it was produced. Each manifest gets a second, post-quantum
signature as well when there is a key for it
([Manifests with two signatures](#manifests-with-two-signatures)).

## C2PA-*style*, not literal C2PA

[C2PA / Content Credentials](https://c2pa.org) is designed for **media assets**
(images/video) with embedded or side-car manifests. Kiln adapts the *model* — a
detached manifest + a signed artifact hash + a signer claim — to HTML/JSON
**content** artifacts. It is genuinely provenance, but it is **not** drop-in
C2PA compliance for a webpage; the manifest shape below is Kiln's own.

## On by default

Since 1.7, every fire signs. Each fired artifact is stored with its signed manifest
(#1929), so a reader can ask whether what it is served is still what was
signed, and a fresh install does that from its first publish:

- **A new install** gets a signing key at `/setup`, generated and stored
  encrypted in the database (`KilnCMS.Provenance.Settings`, AES-256-GCM under
  `secret_key_base`, re-encrypted by `mix kiln.vault.reencrypt` like every
  other stored key). Nothing to configure. Kiln checks that it put
  the key there before using it ([If Kiln refuses the stored RSA key](#if-kiln-refuses-the-stored-rsa-key)).
- **A mounted key wins.** `KILN_PROVENANCE_KEY_FILE`, or the
  `KILN_PROVENANCE_PRIVATE_KEY` variable the compiled config names, is used
  whenever it is set, generated key or not. A mounted file that cannot be read
  is an error, never a quiet fall back to the generated key.
- **A second key signs beside it.** `/setup` also generates an ML-DSA-65 key,
  and an install upgraded without one gets it about ten minutes after it starts
  ([Where the ML-DSA-65 key comes from](#where-the-ml-dsa-65-key-comes-from)).
- **An install with no key keeps working.** An install upgraded to 1.7 without
  a key, or one whose `/setup` could not make one, serves its artifacts
  `unsigned`. Nothing is refused. A platform admin sees a strip on the console
  overview naming `KILN_PROVENANCE_KEY_FILE`, with a button that generates the
  key `/setup` would have.
- **Off is still available.** `KILN_PROVENANCE_ENABLED=false` produces no
  manifest and every `/api/provenance/*` endpoint returns `404`, as before 1.7.

Artifacts fired before a key existed stay `unsigned` until they are fired
again. `mix kiln.refire_all` (or `KilnCMS.Firing.Sweep.run()` over `rpc`) signs
them all.

On a released image, the knobs are environment variables (see
[environment-variables.md](environment-variables.md)):

```bash
KILN_PROVENANCE_KEY_FILE=/run/secrets/kiln-provenance.pem   # optional: a key of your own
KILN_PROVENANCE_RETIRED_KEY_FILES=/etc/kiln/keys/2025.pub.pem
KILN_PROVENANCE_REVOKED_KEY_IDS=sha256:…                    # keys you no longer trust
KILN_PROVENANCE_ML_DSA_KEY_FILE=/run/secrets/kiln-provenance-ml-dsa.pem   # optional: your own second key
KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES=true                # only after a full re-fire
KILN_PROVENANCE_ENABLED=false                               # only to switch it all off
```

From source, the same knobs plus the claim fields:

```elixir
# config/runtime.exs (production)
config :kiln_cms, KilnCMS.Provenance,
  enabled: true,
  signer: "Example Editorial",
  origin: "https://example.com",
  ai_disclosure: :human,
  # Reuse the DKIM key (:dkim), or point at a dedicated content-signing key:
  signing_key: {:env, %{"var" => "KILN_PROVENANCE_PRIVATE_KEY"}},
  # A mounted ML-DSA-65 key; leave it out to use the generated one:
  ml_dsa_signing_key: {:file, %{"path" => "/run/secrets/kiln-provenance-ml-dsa.pem"}},
  # Off by default. See "Require both signatures" before turning it on:
  require_both_signatures: false
```

`signer`, `origin` and `ai_disclosure` default to `:site_name`,
`:public_base_url` and `:human`, which is a reasonable deployment on its own.
`KILN_PROVENANCE_SIGNER`, `KILN_PROVENANCE_ORIGIN` and
`KILN_PROVENANCE_AI_DISCLOSURE` set them without a rebuild.

`signing_key` is resolved through `KilnCMS.Keys` (the same provider mechanism as
DKIM): `:dkim` reuses the mail signing key, once you have
[rotated or accepted it](direct-email-delivery.md#if-kiln-refuses-the-mail-key); `{:env, %{"var" => …}}` and
`{:file, %{"path" => …}}` point at a PKCS#1 RSA PEM (Docker/K8s secret-friendly).

## Using it

Every delivery response advertises its manifest when provenance is on:

```
GET /api/content/post/my-post
→ x-kiln-provenance: /api/provenance/post/my-post?surface=json
```

**The detached manifest** — a consumer fetches this alongside the artifact:

```
GET /api/provenance/post/my-post?surface=json
```

```json
{
  "kiln_provenance": "1.0",
  "artifact": {
    "id": "…document uuid…", "locale": "en",
    "type": "post", "slug": "my-post", "surface": "json",
    "hash": { "alg": "sha-256", "canonicalization": "kiln-jcs-v1", "value": "…base64…" }
  },
  "claim": {
    "signer": "Example Editorial",
    "origin": "https://example.com",
    "version": "…source version uuid…",
    "ai_disclosure": "human",
    "fired_at": "2026-07-17T…Z",
    "signed_at": "2026-07-17T…Z"
  },
  "signed_with": [
    { "alg": "rsa-sha256", "key_id": "sha256:…" },
    { "alg": "ml-dsa-65", "key_id": "sha256:…" }
  ],
  "signature": {
    "alg": "rsa-sha256", "key_id": "sha256:…", "value": "…base64…",
    "additional": [
      { "alg": "ml-dsa-65", "key_id": "sha256:…", "value": "…base64…" }
    ]
  }
}
```

`signed_with` and `additional` are explained under
[Manifests with two signatures](#manifests-with-two-signatures). A manifest made
before they existed has neither.

`artifact.id` and `artifact.locale` say which document was signed: the type and slug
can be the same in another language, or on another site. A manifest from 1.19.0 or
earlier has neither. [Fire the content again](#content-with-no-manifest) to add them.

This is the manifest that was stored when the artifact was fired. If there is none, the
answer is `404` with the code `unsigned`, although the header above still names the URL:

```json
{
  "errors": [
    { "status": "404", "code": "unsigned", "detail": "This content has no signed manifest." }
  ]
}
```

Content fired before 1.7, while there was no signing key or while provenance was
switched off, has none.
[Fire it again](#content-with-no-manifest) to sign it.

**The public key** — for offline verification (PEM + base64 SPKI DER + fingerprint):

```
GET /api/provenance/public-key
→ {
    "alg": "rsa-sha256", "key_id": "sha256:…",       ← the ACTIVE key
    "public_key_pem": "…", "public_key_b64": "…",
    "keys": [                                         ← everything that still verifies
      { "key_id": "sha256:…", "status": "active",  "public_key_pem": "…", … },
      { "key_id": "sha256:…", "status": "retired", "public_key_pem": "…", … }
    ],
    "additional_keys": [                              ← ML-DSA-65 keys, same entry shape as keys[]
      { "key_id": "sha256:…", "alg": "ml-dsa-65", "status": "active", "public_key_pem": "…", … }
    ],
    "revoked": ["sha256:…"],                          ← ids this instance no longer trusts
    "required_signatures": ["rsa-sha256"]             ← what a manifest needs to be verified here
  }
```

Match a manifest's `signature.key_id` against `keys[]` — that is what keeps
manifests published before a key rotation verifiable (see
[Key rotation](#key-rotation)). `revoked` lists the ids of keys the operator
has revoked, ids only, sorted, and `[]` when there are none. A revoked key is
in neither `keys[]` nor `additional_keys[]`; a consumer that cached one should
stop trusting what it signed (see
[Revoke a key you no longer trust](#revoke-a-key-you-no-longer-trust)).
Served with `Cache-Control: public, max-age=300`.

`keys[]` holds RSA keys only, because a tool that loads every entry as an RSA
key would fail on another kind. `additional_keys[]` lists the ML-DSA-65 keys that
can verify a manifest's second signature. Its entries have the same five fields,
with `"alg": "ml-dsa-65"`. At most one is `active`: the mounted key, or else the
generated one. It is `[]` while there is no such key.

If the stored keys or the mounted ML-DSA-65 key can't be read, `additional_keys`
is **left out** and the answer has `Cache-Control: no-store`. A missing field
means "ask again later"; `[]` means there are none. Don't drop a key you already
have because the field is missing.

`required_signatures` lists the algorithms that a manifest's `signed_with` must
name and that the manifest must carry a signature by, to be `verified` here. Each
must verify, except that a signature by an RSA key listed in `revoked` is not
counted when the ML-DSA-65 one is valid. It is `["rsa-sha256"]`, or
`["rsa-sha256", "ml-dsa-65"]` once the operator
[requires both](#require-both-signatures). While RSA is the only one required, a
manifest from before `signed_with` existed is fine too. The field isn't signed,
so it is only as trustworthy as the TLS connection it came over.

**Is this what was signed?** — the question a reader actually has, answered
for every published document whether it was signed or not:

```
GET /api/provenance/verify/post/my-post?surface=json
→ {
    "status": "verified",            ← or "tampered", "unsigned", "unverifiable"
    "type": "post", "slug": "my-post", "locale": "en", "surface": "json",
    "version": "…", "fired_at": "…", "key_id": "sha256:…",
    "reason": null,                  ← why, when unverifiable
    "unaltered": true, "authentic": true,
    "signatures": [                  ← what came of each signature
      { "alg": "rsa-sha256", "key_id": "sha256:…", "result": "valid" },
      { "alg": "ml-dsa-65", "key_id": "sha256:…", "result": "valid" }
    ],
    "claim": { … }
  }
```

The served body is checked against the manifest **stored when it was
fired**:

| `status` | Meaning |
|---|---|
| `verified` | The manifest was made for this document and surface, the body hashes to the manifest's hash, and its signatures are enough: see [the rules](#how-the-verdict-is-reached) |
| `tampered` | Either check fails against a key this instance holds: the body was changed after it was signed, or the manifest was. Also a manifest whose signatures aren't the ones it says it was made with, or that can't be read as a manifest |
| `unsigned` | No manifest was stored: fired before 1.7, while no key resolved or while provenance was switched off. Fire it again to sign it |
| `unverifiable` | Signed with a key this instance no longer holds or has revoked, without an ML-DSA-65 signature it can check while both are required, or for another document or surface; `reason` says which. This is never reported as tampering |

`reason` says why an `unverifiable` artifact could not be checked, and is
`null` for every other status:

| `reason` | Meaning | What to do |
|---|---|---|
| `unknown_key` | The manifest names a key this instance does not hold, or holds in a database row it doesn't trust | Fire the document again. If the key was one you mounted, you can register its public half as retired instead ([Key rotation](#key-rotation)). Never register a key you can't vouch for ([how to tell](#register-a-public-half-from-the-database)) |
| `revoked_key` | The manifest names a key the operator revoked | Re-fire the document to sign it with the current key ([Revoke a key you no longer trust](#revoke-a-key-you-no-longer-trust)) |
| `signature_required` | Both signatures are required, and the manifest has no ML-DSA-65 one | Re-fire the document while there is an ML-DSA-65 key ([Require both signatures](#require-both-signatures)) |
| `signature_not_checked` | Both signatures are required, and this server can't check ML-DSA-65 | Run it on OTP 29.2 with OpenSSL 3.5, as the official image does |
| `other_document` | The signatures are good, and the manifest was made for another document or surface | If the slug changed a moment ago, ask again once the document has been fired. Otherwise the row was changed in the database: find out who can write to it, then re-fire the document |
| `null` | Any other status, or a key or the content type's name that could not be read just now | If the status is `unverifiable`, ask again later. If it stays, fire the document again |

When several apply, `reason` is the first of `revoked_key`, `unknown_key`, `null`
(a key that can't be read just now), `signature_required`, `signature_not_checked`
and `other_document`.

`signatures` has one entry for each signature, with its algorithm, the key it
names and a `result`. It is `[]` when the artifact is `unsigned` or its manifest
can't be read:

| `result` | Meaning |
|---|---|
| `valid` | It verifies against the key it names |
| `invalid` | It fails against a key this instance holds |
| `missing` | `signed_with` names it, and the manifest doesn't carry it |
| `unexpected` | The manifest carries it, and `signed_with` doesn't name it |
| `key_mismatch` | The manifest carries it under another key id than `signed_with` gives |
| `unknown_key` | This instance doesn't hold the key |
| `revoked_key` | The operator revoked the key |
| `key_unavailable` | The stored ML-DSA-65 keys can't be read just now, so whether this instance holds the key isn't known |
| `not_checked` | This release doesn't know the algorithm, or this server can't check it |
| `not_signed` | There is no ML-DSA-65 signature, and both are required. Its `key_id` is `null` |

`missing`, `unexpected`, `key_mismatch` and `key_unavailable` appear only for a
manifest with `signed_with`.

`reason` and `signatures` are additive fields: `status` keeps its four values,
so a client that reads only `status` is unaffected. `key_id` is always the RSA
key's. `authentic` can be `null` beside a `tampered` status: the body was
changed, and the signatures alone don't settle anything. An answer in which a
`result` is `key_unavailable`, or that is `unverifiable` with no `reason`, has
`Cache-Control: no-store`.

Anonymous, `Cache-Control: public, max-age=60`, and covered by the 1.0 API
contract ([overlay-contract.md](overlay-contract.md)).

**Server-side verify** is the older, shorter form of the same verdict:

```
GET /api/provenance/post/my-post/verify
→ {
    "verified": true, "unaltered": true, "authentic": true, "key_id": "sha256:…",
    "signatures": [ { "alg": "rsa-sha256", "key_id": "sha256:…", "result": "valid" }, … ],
    "claim": { … }
  }
```

`verified` is `true` only where the `status` above is `verified`. Everything else is
`false`, content with no manifest included; `unaltered`, `authentic`, `key_id` and
`claim` are then `null` where there is nothing to say. Use the status endpoint to learn
which case it is.

**When no signing key resolves**, the public key endpoint answers `503` with the
standard error envelope and a fixed sentence:

```json
{
  "errors": [
    { "status": "503", "code": "provenance_unavailable", "detail": "Signing key unavailable." }
  ]
}
```

The `detail` is the same whatever the cause. The cause (an unreadable key
file, an unset variable, a revoked key) goes to the server log, once per
cause on each node: `Provenance endpoint answered 503, signing key
unavailable: …`. The other endpoints never answer `503`: a stored manifest is served as
it is, and the status endpoint reports `unsigned` or `unverifiable`.

### Content with no manifest

Kiln signs an artifact only while it fires it, from the document itself. It never signs
what is already stored
([ADR 0124](decisions/0124-the-manifest-endpoint-answers-not-found-for-content-with-no-stored-manifest-and-that-ships-without-a-major-release.md)).

To sign content that has none, make sure that there is a signing key, then fire
everything again:

```bash
/app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"   # mix kiln.refire_all
```

`mix kiln.provenance.coverage` says how much is still unsigned
([How much is signed](#how-much-is-signed)).

If content that was signed turns `unsigned`, it was probably fired again while there was
no usable key, or while provenance was switched off. The console's Home page and the boot
log say if there is a problem with the key. If neither applies, find out who can write to
your database, and check the documents before you fire them again: that replaces each
artifact with a new one made from its document.

## Manifests with two signatures

RSA signatures could be forged by a large enough quantum computer, and a
manifest is meant to be checked for years. So Kiln signs each manifest twice: with
RSA, and with ML-DSA-65 (FIPS 204), which is designed to withstand one
([#3829](https://github.com/The-Verscienta/kiln_cms/issues/3829)).

By default the second signature is an addition: a manifest signed with RSA alone
still counts. An operator can
[require both](#require-both-signatures) once all content has them.

### The shape

`signature` is the RSA signature, where it always was. The ML-DSA-65 one is
inside it, in `additional`. The top-level `signed_with` names every signature the
manifest was made with, by algorithm and key id
([full example](#using-it)).

Both signatures cover the same bytes: the whole manifest without `signature`.
That includes `signed_with`, so a signature that was removed, added or put under
another key id is noticed. A verifier that knows only `signature` still works.

You may meet three kinds of manifest:

| Manifest | When |
|---|---|
| `signed_with` names both | Fired while there was an ML-DSA-65 key to sign with |
| `signed_with` names `rsa-sha256` only | Fired while there was none |
| No `signed_with` | Fired by an earlier release. Signed with RSA |

A missing ML-DSA-65 key never stops a page from publishing. The manifest is then
signed with RSA alone and says so, and each node logs `Provenance: manifests get
an RSA signature alone.` with the cause, once per cause. The document keeps that
manifest until it is fired again.

Without an RSA key there is no manifest at all: the ML-DSA-65 key never signs
alone.

The second signature adds about 4.5 KB to the manifest of each surface. A
published document has four surfaces.

**Don't hash or compare manifests.** An ML-DSA-65 signature is randomised, so
signing the same content twice gives two different, equally valid ones. Firing
content again therefore changes its manifest even when the content is the same.

### Where the ML-DSA-65 key comes from

You normally have nothing to do. The official image can use ML-DSA-65; a build of
your own needs Erlang/OTP 29.2 on OpenSSL 3.5.

- **A new install** gets the key at `/setup`, with the RSA one. The console
  overview's button for an install with no key makes both too. If the ML-DSA-65
  key can't be made, that is logged and setup still succeeds.
- **An existing install** gets one from a background job
  (`KilnCMS.Provenance.GenerateMlDsaKeyWorker`), about ten minutes after a node
  starts. The delay lets a rolling deploy finish first, because a node of an older
  release can't publish the new key. The job runs only while provenance is on and
  there is an RSA key, generated or mounted. Setting
  `config :kiln_cms, :ml_dsa_key_generation_on_boot, false` in source turns it off.
- **A key of your own** is used if you mount it, as below.

The generated key is stored in the database (`provenance_signing_keys`),
encrypted under `SECRET_KEY_BASE` like the generated RSA key.
`mix kiln.vault.reencrypt` covers it.

### Mount an ML-DSA-65 key of your own

Do this if you don't want the key in the database. If you mount your RSA key for
that reason, mount this one too. You need to be able to change the deployment's
files and environment, and OpenSSL 3.5 or later.

1. **Make the key and its public half:**

   ```bash
   openssl genpkey -algorithm ML-DSA-65 -out kiln-provenance-ml-dsa.pem
   openssl pkey -in kiln-provenance-ml-dsa.pem -pubout -out kiln-provenance-ml-dsa.pub.pem
   ```

   The private key file must not have a passphrase.
2. **Put the private key on every node**, readable by Kiln and by no one else, and
   set its path on every node:

   ```bash
   KILN_PROVENANCE_ML_DSA_KEY_FILE=/run/secrets/kiln-provenance-ml-dsa.pem
   ```
3. **Restart every node.** A node that doesn't know the new key yet reads what the
   others sign with it as `unverifiable`, with the reason `unknown_key`. To avoid
   that during a rolling restart, first roll out the public half in
   `KILN_PROVENANCE_RETIRED_KEY_FILES`.
4. **Check it.** `GET /api/provenance/public-key` lists the key in
   `additional_keys[]` as `active`. Its `key_id` is `sha256:` and what this prints:

   ```bash
   openssl pkey -pubin -in kiln-provenance-ml-dsa.pub.pem -outform DER | openssl dgst -sha256
   ```

A key that was generated earlier is then listed as `retired`, and what it signed
keeps verifying. Before you replace or unmount a mounted key, register its public
half in `KILN_PROVENANCE_RETIRED_KEY_FILES`, or what it signed turns
`unverifiable`.

### Check the key, and try again

Ask a running node what state the key is in:

```bash
/app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.MlDsaKey.status())"
```

`:available` means the key can sign, so new manifests get both signatures as long as
the RSA key works too. Anything else is a problem from this table. A platform admin
sees the same in the console, under **Configure → Outbound → Content signing**.

| Status | Meaning | What to do |
|---|---|---|
| `:missing` | No key has been made yet | Wait ten minutes after a restart, or run the job now (below) |
| `:undecryptable` | `SECRET_KEY_BASE` doesn't open the stored key | If the secret was changed, set `PREVIOUS_SECRET_KEY_BASE` to the old one and run `mix kiln.vault.reencrypt`. If the old one is lost, [rotate the key](#rotate-the-generated-ml-dsa-65-key) |
| `:rejected` | The stored key's private half is missing, or its parts don't belong together. The row was changed outside Kiln | Find out what changed it, then [rotate the key](#rotate-the-generated-ml-dsa-65-key) |
| `{:revoked, id}` | The key that would sign is [revoked](#revoke-a-key-you-no-longer-trust) | If Kiln generated it, [rotate it](#rotate-the-generated-ml-dsa-65-key). If you mounted it, mount another |
| `{:unreadable, reason}` | `KILN_PROVENANCE_ML_DSA_KEY_FILE` names a file that can't be read or holds no usable ML-DSA-65 key | Correct the path or the file. The boot log says what is wrong with it |
| `:unavailable` | The database couldn't be read just now | Ask again |
| `:unsupported` | This server can't use ML-DSA-65 | Run Kiln on OTP 29.2 with OpenSSL 3.5, as the official image does |

To make a missing key without waiting, restart a node and wait ten minutes, or run
the job by hand once every node is upgraded:

```bash
/app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.GenerateMlDsaKeyWorker.perform(%Oban.Job{}))"
```

It prints `:ok` when it is done or has nothing to do, so check the status again.
`{:snooze, 30}` means there is no RSA key yet, or this node can't use ML-DSA-65.

**Kiln never replaces a key by itself.** A generated key that can't sign stays
where it is, and no other is made beside it. For a stored key, the way out is to
[rotate it](#rotate-the-generated-ml-dsa-65-key). That works for one that can't be
decrypted, was altered or is revoked. A mounted key that can't be used isn't replaced
by the generated one either: manifests get an RSA signature alone until you correct it.

What a broken key signed is a separate question:

- **Only the private half is lost or doesn't open.** The key can't sign, and what it
  signed still verifies.
- **The public half doesn't open with any `SECRET_KEY_BASE` you have set.** What the
  key signed reads `unknown_key`, even though the RSA signature is valid. If you
  still have the old secret, set it and re-encrypt, and the content verifies again.
  If you don't, rotate the key and fire that content again.
- **The row was changed outside Kiln.** What the key signed reads `unknown_key` if
  the public half no longer passes its check. Rotate the key and fire that content
  again.

### Register a public half from the database

The `public_key_pem` column holds the public half in the clear, for the ML-DSA-65
keys (`provenance_signing_keys`) and for the generated RSA key
(`provenance_settings`). Listing it in `KILN_PROVENANCE_RETIRED_KEY_FILES` tells Kiln
to trust everything that key signed. Kiln can't check that for you, and anyone who
can write to your database can put another key there. So prefer to fire the content
again once there is a sound key (`mix kiln.refire_all`, or `KilnCMS.Firing.Sweep.run()`
over `rpc`).

- **Never register a key from a row that was changed outside Kiln.** The Content
  signing page says so about an ML-DSA-65 key: "the key's row was changed outside
  Kiln".
- **If the row only doesn't open,** register the key only after you have checked its
  id against a copy kept outside the database:

  1. Save the column's value as `old.pub.pem`.
  2. Work out its id:

     ```bash
     openssl pkey -pubin -in old.pub.pem -outform DER | openssl dgst -sha256
     ```
  3. Compare the 64 hex digits with the id in a copy from before the trouble: the
     public half you saved after rotating, a saved answer of
     `GET /api/provenance/public-key`, or a manifest that someone else kept. The
     `key_id` column beside the key proves nothing.
  4. Only if they are the same, put the file on every node, add its path to
     `KILN_PROVENANCE_RETIRED_KEY_FILES` and restart.

  With no such copy, don't register the key.

### How the verdict is reached

Every signature is checked first, and then the first rule that fits decides:

1. **`tampered`** if the body's hash differs, if any signature is `invalid`,
   `missing`, `unexpected` or `key_mismatch`, or if the manifest is malformed.
   Malformed includes a `signed_with` that doesn't name `rsa-sha256`, names an
   algorithm twice or isn't a list of `alg` and `key_id` pairs, and `additional`
   signatures with no `signed_with`.
2. **`verified`** if the ML-DSA-65 signature is `valid` and the RSA one is `valid`
   or by a `revoked_key`.
3. **`verified`** if the RSA signature is `valid` and there is no ML-DSA-65
   signature, or this server can't check it (`not_checked`). With
   [both required](#require-both-signatures), this rule doesn't apply.
4. **`unverifiable`** otherwise.

So with an ML-DSA-65 signature there, both have to be right. A valid RSA signature
beside an ML-DSA-65 one whose key is unknown, revoked or unreadable is
`unverifiable`. A valid ML-DSA-65 signature beside an **unknown** RSA key is too:
anyone can write a key id that this instance has never held.

A **revoked** RSA key is different, because revoking it is the operator's own
statement. Its manifests then rest on the ML-DSA-65 signature alone. That is the
way on if RSA is broken, or if the RSA key leaks.

An algorithm this release doesn't know, named in `signed_with`, is reported
`not_checked` and never decides.

Last, a manifest that is `verified` by these rules must have been made for the document
and surface you asked for: its `artifact` has to name the same id, language, type, slug and
surface. If not, the answer is `unverifiable` with the reason `other_document`. A manifest
from 1.19.0 or earlier names no id or language, so only the rest is compared, and on the
`json` surface the id in the body.

### What the second signature doesn't do

- **By default it doesn't stop someone who can forge RSA.** A manifest with an RSA
  signature alone is `verified`, as every manifest from before the second signature
  has to be. Only [requiring both](#require-both-signatures) changes that.
- **It doesn't cover history.** History anchors, governance checkpoints and version
  signatures have an RSA signature only. They ignore the setting below.
- **It doesn't protect against someone who holds both keys.** Both generated keys
  are in the same database, sealed under the same `SECRET_KEY_BASE`.

## Require both signatures

With `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES` on, a manifest that rests on RSA
alone is `unverifiable` instead of `verified`. It is off by default, because
content published before you had an ML-DSA-65 key has one signature until it is
fired again.

You need shell access to the deployment. The commands are for a release; from a
checkout, use the `mix` form in the comments.

1. **Upgrade every node.** An older release signs with RSA alone and ignores the
   setting.
2. **Wait for the ML-DSA-65 key**, about ten minutes, or
   [mount one](#mount-an-ml-dsa-65-key-of-your-own). Go on when this prints
   `:available`, and `additional_keys[]` on `GET /api/provenance/public-key` has an
   `active` entry:

   ```bash
   /app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.MlDsaKey.status())"
   ```
3. **Fire all published content again**, so that it gets both signatures:

   ```bash
   /app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"   # mix kiln.refire_all
   ```

   The jobs run in the background. This counts the ones left, and prints `0` when
   they are done:

   ```bash
   /app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Firing.Sweep.pending())"
   ```
4. **Check the coverage** until every published artifact has both:

   ```bash
   /app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.coverage(nil, key_ids: :manifest))"   # mix kiln.provenance.coverage
   ```

   `both_signed` must equal `total`. The `mix` task prints the same numbers as
   "Both signatures" and "Published artifacts":

   ```
   Published artifacts: 412
   Signed:              412
   Verifiable:          412
   Both signatures:     412
   Share verifiable:    100.0%
   ```

   If it stays lower, look for `:firing` jobs that failed, and fire again.
5. **Turn it on, on every node, and restart them:**

   ```bash
   KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES=true
   ```

`GET /api/provenance/public-key` now lists both algorithms in
`required_signatures`, and `GET /api/provenance/verify/:type/:slug` still says
`verified`. Copies of older manifests that someone else kept no longer count for a
verifier that follows `required_signatures`.

A valid ML-DSA-65 signature beside a revoked RSA key is still `verified`: both
signatures have to be there, and the revoked one isn't counted.

### After a rollback

An older release fires content with an RSA signature alone. It also ignores the
setting. When you upgrade again:

1. Upgrade with the setting off, so that what was published meanwhile stays
   `verified`.
2. Fire everything again and check the coverage, as in steps 3 and 4 above.
3. Turn the setting back on.

Use the coverage command above and not the telemetry gauge for this. The gauge
counts from key ids stored beside the manifests, and an older release doesn't
update them.

### What can go wrong with both required

- **The console overview says "Newly published content can't be verified: two
  signatures are required, and there is no ML-DSA-65 key to make the second."**
  Platform admins see it, with what to do. The boot log says the same, starting
  `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES is on and nothing can be signed with
  ML-DSA-65`. Turn the setting off until there is a key
  ([the states](#check-the-key-and-try-again)), then fire again what was published
  meanwhile.
- **Older content reads `unverifiable` with `"reason": "signature_required"`.** It
  hasn't been fired since there was an ML-DSA-65 key. Fire it again.
- **Everything reads `unverifiable` with `"reason": "signature_not_checked"`.** That
  server can't check ML-DSA-65. It needs OTP 29.2 on OpenSSL 3.5.
- **`GET /api/provenance/:type/:slug/verify` answers `"verified": false`.** The stored
  manifest has no ML-DSA-65 signature that counts. For the reason, ask
  `GET /api/provenance/verify/:type/:slug`.

## Verifying independently

Someone with a copy of the artifact (a browser, an edge cache, an air-gapped
mirror: see #341/#353) can check it without asking our server for a verdict. They
need the artifact, its manifest and the published keys.

1. **Download the three files.** Get the keys over HTTPS and keep them: they, and
   `required_signatures` with them, are what you trust.

   ```bash
   curl -fsS https://example.com/api/content/post/my-post -o artifact.json
   curl -fsS "https://example.com/api/provenance/post/my-post?surface=json" -o manifest.json
   curl -fsS https://example.com/api/provenance/public-key -o keys.json
   ```

   Fetch the artifact without `?fields=`, `?expand=` or `?variant_key=`. Those
   change the body, and the manifest is about the whole one.
2. **Save this as `verify.sh`.** It needs `jq` and OpenSSL 3.5 or later. macOS's
   own `/usr/bin/openssl` is LibreSSL and can't check ML-DSA-65.

   ```bash
   #!/usr/bin/env bash
   # verify.sh artifact.json manifest.json keys.json
   set -euo pipefail
   artifact=$1 manifest=$2 keys=$3
   tmp=$(mktemp -d)
   trap 'rm -rf "$tmp"' EXIT
   fail() { echo "NOT VERIFIED: $*" >&2; exit 1; }

   # 1. The body hashes to the hash in the manifest.
   hash=$(jq -cSj . "$artifact" | openssl dgst -sha256 -binary | openssl base64 -A)
   [ "$hash" = "$(jq -r .artifact.hash.value "$manifest")" ] || fail "the body was changed"

   # 2. signed_with names the signatures the manifest carries, and no others.
   #    An older manifest has no signed_with, and one RSA signature.
   jq -e '[.signature, (.signature.additional // [])[]] | map({alg, key_id})' "$manifest" >"$tmp/carried"
   jq -e --slurpfile carried "$tmp/carried" '
     ($carried[0] | sort) as $c
     | .signature.alg == "rsa-sha256"
       and ($c | map(.alg) | unique | length) == ($c | length)
       and (if has("signed_with") then (.signed_with | sort) == $c else ($c | length) == 1 end)
   ' "$manifest" >/dev/null || fail "the signatures are not the ones signed_with names"

   # 3. It has a signature by every algorithm the instance requires.
   jq -e --slurpfile carried "$tmp/carried" \
     '(.required_signatures // ["rsa-sha256"]) - ($carried[0] | map(.alg)) == []' \
     "$keys" >/dev/null || fail "a required signature is not there"

   # 4. Each signature covers the manifest without "signature".
   jq -cSj 'del(.signature)' "$manifest" >"$tmp/payload"

   check() { # algorithm, the list its keys are published in -> what came of it
     id=$(jq -r --arg alg "$1" '.[] | select(.alg == $alg) | .key_id' "$tmp/carried")
     [ -n "$id" ] || { echo none; return; }
     if jq -e --arg id "$id" '(.revoked // []) | index($id)' "$keys" >/dev/null; then echo revoked; return; fi
     jq -r --arg id "$id" --arg list "$2" \
       '(.[$list] // [])[] | select(.key_id == $id) | .public_key_pem' "$keys" >"$tmp/key.pem"
     [ -s "$tmp/key.pem" ] || { echo unknown; return; }
     jq -r --arg alg "$1" '.signature, (.signature.additional // [])[] | select(.alg == $alg) | .value' \
       "$manifest" | openssl base64 -d -A >"$tmp/signature"
     case $1 in
       rsa-sha256) openssl dgst -sha256 -verify "$tmp/key.pem" -signature "$tmp/signature" "$tmp/payload" ;;
       ml-dsa-65) openssl pkeyutl -verify -pubin -inkey "$tmp/key.pem" -rawin -in "$tmp/payload" -sigfile "$tmp/signature" ;;
     esac >/dev/null 2>&1 && echo valid || echo invalid
   }

   rsa=$(check rsa-sha256 keys)
   ml_dsa=$(check ml-dsa-65 additional_keys)

   # 5. Both must be valid, except that a revoked RSA key is not counted against a
   #    valid ML-DSA-65 signature. RSA alone is enough when it is all there is.
   case "$rsa $ml_dsa" in
     "valid valid" | "revoked valid" | "valid none") echo "VERIFIED (RSA $rsa, ML-DSA-65 $ml_dsa)" ;;
     *) fail "RSA $rsa, ML-DSA-65 $ml_dsa" ;;
   esac
   ```
3. **Run it:**

   ```bash
   bash verify.sh artifact.json manifest.json keys.json
   ```

   ```
   VERIFIED (RSA valid, ML-DSA-65 valid)
   ```

`VERIFIED` means the content is exactly what we signed, at the stated version, with
the stated AI disclosure. It doesn't mean it is the newest version, or the page you
asked for. Compare `artifact.type`, `artifact.slug`, `artifact.locale`,
`artifact.surface`, `claim.origin` and `claim.fired_at` with what you expect, and
`artifact.id` with the `id` in the `json` artifact. `ML-DSA-65 none` means the manifest has an RSA
signature alone, and proves as much as RSA does.

| It says | Meaning |
|---|---|
| `the body was changed` | The artifact doesn't hash to the manifest's hash. Also what you get for a number the encoder writes differently (below) |
| `the signatures are not the ones signed_with names` | A signature was removed, added or put under another key id |
| `a required signature is not there` | The instance requires both, and this manifest has an RSA signature alone. An older copy of an honest manifest looks like this too |
| `RSA …, ML-DSA-65 …` | One of them is `invalid`, or by a key that is `revoked` or `unknown` to the instance |

### If you write your own verifier

The canonical form (`kiln-jcs-v1`) is JSON with the object keys sorted and no
insignificant whitespace, in UTF-8. `jq -cSj .` produces it for ordinary content.
Encoders disagree on some numbers, such as very large or very small ones, so
compare with Kiln's own form (`KilnCMS.Provenance.Canonical`) if a body with those
doesn't match.

The ML-DSA-65 signature is over the message itself (not a digest of it), with the
empty context string.

These rules keep a verifier working with later releases:

- **Ignore fields you don't know, but keep them in what you verify.** Remove
  only `signature` from the manifest you received. Don't rebuild it from the
  fields you know: the signature covers the others too, and would fail.
- **Don't fail on an algorithm you don't know** when `signed_with` names it.
  Don't count it as a valid signature either.
- **Always compare `signed_with` with the signatures that are there.** Without
  that, a removed ML-DSA-65 signature goes unnoticed.
- **Apply `required_signatures`.** A `signed_with` that names RSA alone is honest,
  and not enough where both are required.

## Key rotation

Signatures name the key that made them, and verification resolves *that* key —
never "whatever is signing today". Rotating the signing key would otherwise
blind everything signed before the rotation, which is the opposite of what an
audit trail is for.

Which steps apply depends on the key:

| Key | How to replace it |
|---|---|
| The ML-DSA-65 key Kiln generated | [Rotate it](#rotate-the-generated-ml-dsa-65-key) in the console or from a shell |
| The RSA key `/setup` generated | [Mount a key of your own](#move-off-the-generated-rsa-key). It has no rotate action |
| A key you mounted, of either kind | [Register its public half, then mount another](#rotate-a-key-you-mounted) |

If the old key leaked, follow
[Revoke a key you no longer trust](#revoke-a-key-you-no-longer-trust): replacing a key
doesn't stop Kiln from trusting the old one.

### Rotate the generated ML-DSA-65 key

This makes a new key and retires the old one. Do it when your policy asks for a new
key now and then, when the key can't sign any more
([the states](#check-the-key-and-try-again)), or when it leaked.

**It can't be undone:** the old key's private half is erased.

**If `SECRET_KEY_BASE` leaked, change that first** and restart every node on the new
one ([how](secrets-rotation.md#secret_key_base)). The new key is encrypted under the
secret the server is running with. Made too early, it is protected by the leaked one.

You need to be a platform admin. An admin of one site can't open the page.

1. **Open Configure → Outbound → Content signing** (`/editor/content-signing`). The
   **ML-DSA-65 key** card shows the key's id, a badge such as **Signs new content**,
   and whether what the key signed can be verified. Write the id down if the key
   leaked: you need it to revoke it.
2. **Select Rotate key**, and confirm. The question says what happens to content the
   old key signed.
3. **Save the new public key.** The page says "Key rotated. New content is signed with
   the new key." and shows a card, **The new key**. Select **Copy the public key** and
   save it as a file outside the database, for example in your password manager. If
   you ever [restore an older backup](#after-you-restore-an-older-database), it lets you
   go on verifying what the new key signed.
4. **Look at the old key** under **Retired ML-DSA-65 keys**. "Does it still verify?"
   says **Yes** if it did before.
5. **Check what others see.** Answers are cached for five minutes, so an outside
   verifier may need that long to see the new key:

   ```bash
   curl -fsS https://example.com/api/provenance/public-key \
     | jq '[.additional_keys[] | {key_id, status}]'
   ```

   ```json
   [
     { "key_id": "sha256:9b2e…", "status": "active" },
     { "key_id": "sha256:77e0…", "status": "retired" }
   ]
   ```

After an ordinary rotation you are done. There is nothing to restart and nothing to
fire again. If the old key could not sign, fire again what was published meanwhile: it
has an RSA signature alone.

#### From a shell

Use this when you can't use the console. While the console shares its address with
the sites of several organizations (`KILN_CONSOLE_HOST` unset), the page shows the
keys and no button, and the shell is the only way.

1. **See which key there is.** This changes nothing:

   ```bash
   /app/bin/kiln_cms rpc 'KilnCMS.Release.rotate_provenance_signing_key()'
   ```

   ```
   The stored ML-DSA-65 provenance signing key is sha256:77e0…
   It signs manifests.
   What it signed can be verified.
   Nothing changed. To replace it, which erases its private half and can't be undone:
     bin/kiln_cms rpc 'KilnCMS.Release.rotate_provenance_signing_key("sha256:77e0…")'
   ```
2. **Run the command it printed,** with the full id. If the key's id was altered in
   the database, the printed command has the id of its row instead, a UUID. Both work.

   ```
   Rotated the ML-DSA-65 provenance signing key. The new one is sha256:9b2e…
   What the old one signed can be verified.
   This doesn't revoke the old one. If it leaked, list its id in KILN_PROVENANCE_REVOKED_KEY_IDS, restart every node, and fire that content again.
   Keep a copy of the new public half outside the database. An outside verifier may need five minutes to see it. This is in the instance security log.
   ```
3. **Save the new public half** outside the database:

   ```bash
   curl -fsS https://example.com/api/provenance/public-key \
     | jq -r '.additional_keys[] | select(.status == "active") | .public_key_pem' \
     > kiln-provenance-ml-dsa.pub.pem
   ```

   Check that it is the new one: this prints the digits of the new id. If it doesn't,
   you got a cached answer. Wait five minutes and fetch it again.

   ```bash
   openssl pkey -pubin -in kiln-provenance-ml-dsa.pub.pem -outform DER | openssl dgst -sha256
   ```

Use `rpc` on a running node, never `eval`. `rpc` exits with 0 even when the rotation is
refused. A script that must fail then matches the result:

```bash
/app/bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.rotate_provenance_signing_key("sha256:77e0…")'
```

#### What rotating does and doesn't do

- **Every node uses the new key at once.** Keys are read from the database. A document
  that is being fired at that moment may still get the old key's signature.
- **Old content verifies afterwards only if it could before.** The old public half is
  kept as it was. If it didn't open, or its row was changed, rotating doesn't make it
  good again. Fire that content again.
- **It doesn't revoke the old key.** Kiln goes on trusting it, as a retired key.
- **The erased private half can still exist elsewhere:** in database backups, in WAL
  archives, and in the table's own files until Postgres vacuums them. It is encrypted
  there, under the `SECRET_KEY_BASE` of that time. If someone may have both, revoke the
  key.
- **It doesn't touch the RSA key,** nor the signatures on a document's history, which
  are RSA only.
- **It is recorded** in the [instance security log](security-events.md#the-instance-log)
  as "Provenance signing key rotated", with both ids. If that can't be written, nothing
  is rotated.

#### When a rotation is refused

The console puts the reason where the button would be, or in a message after you
select it. The shell prints `The signing key was not rotated:` and the reason. Nothing
has changed, except that after "The database could not be read or written" you have to
look which key is in use.

| The console says | The shell says | What to do |
|---|---|---|
| Content signing is off, so no key can be rotated. | `provenance is off, so no signing key is replaced` | Turn `KILN_PROVENANCE_ENABLED` back on first |
| A mounted key can't be rotated here, and a new stored key would not sign while one is mounted. … | `an ML-DSA-65 key is mounted (…), so a new stored one would not sign. …` | [Mount another key](#rotate-a-key-you-mounted) |
| This server can't use ML-DSA-65 keys: … | `this server can't make one: …` | Run Kiln on OTP 29.2 with OpenSSL 3.5, as the official image does |
| There is no stored key to rotate yet. | `there is no active stored ML-DSA-65 provenance signing key to replace` | [Have Kiln make one](#check-the-key-and-try-again) |
| Nothing was changed: the key this page was showing is no longer the one in use. … | `the key named is not the active stored ML-DSA-65 provenance signing key. …` | Someone else, or an earlier click, may have rotated it. Look at the active key before you try again |
| The database could not be read or written. … | `the database could not be read or written. …` | Check which key is active, then try again |
| Only platform administrators can change the signing keys. | | Ask a platform admin |
| That's off while the console shares its address with your organizations' sites. … | | [Use the shell](#rotate-the-generated-ml-dsa-65-key) (under "From a shell"), or set `KILN_CONSOLE_HOST` |
| | `No stored provenance signing key has the id …` | Copy the full id from the first command |
| | `This needs the running application …` | Use `rpc`, not `eval` |

**While a key is mounted,** the one Kiln generated stays in the database, private half
included, and can't be rotated. It signs nothing, and what it signed keeps verifying.
If you don't want it trusted, [revoke its id](#revoke-a-key-you-no-longer-trust).

### Forget a retired key

A retired key stays in the database, because checking what it signed needs its public
half. One case is different: a key whose public half opens with no `SECRET_KEY_BASE`
you have. It verifies nothing, and `mix kiln.vault.reencrypt` reports it as unreadable
every time. You can delete such a key, and only such a key.

**Do it only when the old secret is lost for good.** Until then, setting it as
`PREVIOUS_SECRET_KEY_BASE` and re-encrypting brings the key back. Once deleted, nothing
does.

- **In the console:** on **Content signing**, find the key under **Retired ML-DSA-65
  keys** and select **Forget**. The button is there only for a key that can be
  forgotten. Confirm, and the page says "Retired key deleted."
- **From a shell,** with the key's id or the row id that re-encrypting printed:

  ```bash
  /app/bin/kiln_cms rpc 'KilnCMS.Release.forget_provenance_signing_key("sha256:77e0…")'
  ```

If you registered the key's public half in `KILN_PROVENANCE_RETIRED_KEY_FILES`, what it
signed still verifies. Keep it listed there. A deletion is in the instance security log
as "Retired provenance signing key deleted".

It is refused for the key in use ("Rotate it before you forget it"), for one that still
opens, and for one whose row was changed outside Kiln, which is left for you to look at.

### After you restore an older database

A database from before the rotation has the old key as the active one again, private
half included. The new key isn't in it, so Kiln no longer publishes or accepts it, and
copies of content signed with it stop verifying.

1. **Keep every revoked id listed.** The restored deployment needs the same
   `KILN_PROVENANCE_REVOKED_KEY_IDS`, or a leaked key is trusted again.
2. **Register the newer key.** Put the public half you saved after rotating on every
   node, add its path to `KILN_PROVENANCE_RETIRED_KEY_FILES` and restart. Skip this if
   that key is revoked.
3. **Rotate again,** as above, and save the new public half.
4. **If the old key is revoked, fire the published content again.** The restored content
   carries its signature.

### Move off the generated RSA key

The RSA key `/setup` generated has no rotate action. History anchors, checkpoints and
version signatures rest on it as well as manifests, and those can't be signed again.
Mount a key of your own instead. It signs from then on. The generated key stays in the
database and `KeyRegistry` lists it as retired, so everything it signed keeps verifying
with no further step, unless Kiln refuses that key
([below](#if-kiln-refuses-the-stored-rsa-key)): accept it first. If you no longer trust the generated key, revoke it as well
([Revoke a key you no longer trust](#revoke-a-key-you-no-longer-trust)).

### If Kiln refuses the stored RSA key

Kiln encrypts the generated RSA key in a way that it uses for signing keys alone, and
uses the key only if it is stored like that. A key that someone put in your database is
refused. A refused key signs nothing, verifies nothing and isn't published. With no key
mounted, new content is served `unsigned`, and the console's Home page says that the
stored signing key is refused.

**After an upgrade from 1.18.1 or earlier, accept your key once.** Those releases
stored it like any other secret, and nothing in the database tells your key from one that
was put there. A key you mounted isn't affected, but the generated key that signed your
older content is refused as well until you accept it.

A key is also refused if:

- a node on 1.18.1 or older generated it
- you restored a backup from such a release, or from before you accepted the key

**Before the upgrade,** save the answer of `GET /api/provenance/public-key` somewhere
outside the database. A manifest that someone else kept from earlier works too, and an
older copy is better: it is less likely to be from after a change.

To settle a refused key, once every node runs the new release (an older one can't read an
accepted key, and signs nothing once it restarts):

1. See its id. This changes nothing:

   ```bash
   /app/bin/kiln_cms rpc "KilnCMS.Release.trust_provenance_rsa_key()"
   ```
2. Compare the id with your copy. The id printed is the stored key's, whoever made it,
   so it proves nothing by itself.
3. If they are the same, accept the key:

   ```bash
   /app/bin/kiln_cms rpc 'KilnCMS.Release.trust_provenance_rsa_key("sha256:4f1c…")'
   ```

   Then fire everything again, with `mix kiln.refire_all` or:

   ```bash
   /app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"
   ```

   What was fired while the key was refused is unsigned. That is more than what you
   published: about ten minutes after the upgrade Kiln also
   [repairs formatted text](extending-content.md) that an earlier release stored
   uncleaned, and fires each document it changes. History anchors and version rows
   written meanwhile stay unsigned. The instance security log records the acceptance as
   `provenance_key_trusted`.
4. If they differ, or you have no copy, don't accept it. Find out who can write to your
   database, [mount a key of your own](#move-off-the-generated-rsa-key) and fire
   published content again.

**If you roll back to 1.18.1 or earlier afterwards,** that release can't read an accepted
key, or one that a newer release generated. It says that the key can't be decrypted, signs
nothing with it, and can't verify what it signed. Upgrade again and the key works, with
nothing to accept. While you are rolled back:

- Change the image only. Rolling back the database migration would destroy the key, so Kiln
  refuses to while one is stored.
- Ignore the older release's advice to mount a new key and register `public_key_pem` from
  the database. Your key isn't lost, and registering a public half that someone changed
  makes Kiln trust theirs
  ([how to check one](#register-a-public-half-from-the-database)).
- Don't change `SECRET_KEY_BASE`, because the older release doesn't re-encrypt this key. If
  you did, run `mix kiln.vault.reencrypt` again after the upgrade, with the old secret.

Accept the key soon after the upgrade. If you suspect that someone else had access to your
database or a backup of it, don't accept the key:
[mount a new one](#move-off-the-generated-rsa-key).

The mail signing key is separate. If you sign content with it (`signing_key: :dkim`), see
[If Kiln refuses the mail key](direct-email-delivery.md#if-kiln-refuses-the-mail-key).

### Rotate a key you mounted

Register the outgoing key's **public half** before you mount the new one. From the
environment:

```bash
KILN_PROVENANCE_RETIRED_KEY_FILES=/etc/kiln/keys/2025-provenance.pub.pem,/etc/kiln/keys/2024.pub.pem
```

or, from source, with the full provider vocabulary:

```elixir
config :kiln_cms, KilnCMS.Provenance,
  signing_key: {:env, %{"var" => "KILN_PROVENANCE_PRIVATE_KEY"}},
  retired_keys: [
    {:file, %{"path" => "/etc/kiln/keys/2025-provenance.pub.pem"}},
    {:env, %{"var" => "KILN_PROVENANCE_RETIRED_2024"}}
  ]
```

`retired_keys` entries are `KilnCMS.Keys` provider tuples (`:env` / `:file`) or
a raw PEM. The env var is paths only, because a PEM is multi-line and `.env`
parsers generally are not; it lands in a separate `retired_key_files` key that
`KeyRegistry.retired/0` **unions** with `retired_keys`, so setting it can only
add verification keys — never silently drop one configured in source.

The public half is all verification needs, so once it is registered **the
retired private key can be destroyed** — that is the point of registering the
public one. Register first, destroy second: until the public half is registered
those old signatures resolve to `{:error, {:unknown_key_id, …}}`, and with the
private half already gone there is nothing left to derive it from. A private key
PEM is accepted too (public half derived), but publishing the public half is
the better habit. Get the public half of a key you still hold with:

```bash
openssl rsa -in provenance.pem -pubout -out provenance.pub.pem
```

**ML-DSA-65 public keys are accepted too,** in both lists, as a
`BEGIN PUBLIC KEY` PEM. They are published in `additional_keys[]` with the
status `retired`, and verify a manifest's second signature only: history
anchors, checkpoints and version signatures are RSA. Register the public half of
a mounted ML-DSA-65 key before you replace it
([how to make the file](#mount-an-ml-dsa-65-key-of-your-own)). A generated one
needs no such step: it is listed as retired once a mounted key takes its place, or once
you [rotate it](#rotate-the-generated-ml-dsa-65-key). The other ML-DSA sizes (44 and 87) are not accepted. A
release older than this one logs a warning for the entry and skips it.

An entry that can't be read is logged and skipped, so one bad path can't take
down verification for the keys that do resolve. A `key_id` matching nothing is
reported as *unverifiable* — never as a failed signature: not holding a key
says nothing about the content, and conflating the two would slander your own
archive. `KilnCMS.Provenance.KeyRegistry` owns this resolution, and the
tamper-evident history anchors (#356) verify through the same registry.

## Revoke a key you no longer trust

Rotation keeps the old key trusted, which is right when you retire a key and
wrong when you no longer trust it: anything signed with it would still
verify. Revoking a key by its id stops that. A revoked key:

- **verifies nothing.** A manifest that rests on it reads `unverifiable` with
  `"reason": "revoked_key"`. The exception is a revoked RSA key on a manifest that
  has a valid ML-DSA-65 signature as well: that manifest stays `verified`, on the
  ML-DSA-65 signature alone. If you want such content to stop verifying too, revoke
  both keys.
- **is never published.** It is left out of `keys[]` and `additional_keys[]` on
  `/api/provenance/public-key`, and its id is listed in `revoked` instead.
- **never signs.** If it is the active RSA key, nothing is signed until a new key
  is mounted. If it is the active ML-DSA-65 key, manifests get an RSA signature
  alone until there is a new one: mounted, or made by rotating the generated key.

That holds however the key is registered: a retired key file, the key
`/setup` generated (which is otherwise trusted as retired once a mounted key
replaces it), or the mounted key itself. It holds for ML-DSA-65 keys as well: a
manifest with two signatures whose ML-DSA-65 key is revoked reads
`unverifiable`, even if its RSA signature is valid. You need to be able to change the
deployment's environment and restart it. Nothing in the console revokes a key.

For the ML-DSA-65 key Kiln generated, follow
[If the generated ML-DSA-65 key leaked](#if-the-generated-ml-dsa-65-key-leaked), where
the order matters. For any other key:

1. **Find the key's id.** An id is `sha256:` and 64 hex digits. Look it up
   in one of these places:
   - `keys[].key_id` on `GET /api/provenance/public-key` (`additional_keys[]`
     for an ML-DSA-65 key), or `signature.key_id` in a manifest the key signed.
   - On **Configure → Outbound → Content signing** in the console, for platform
     admins: the RSA key, the ML-DSA-65 key and the retired ones.
   - For the key `/setup` generated, run `SELECT key_id FROM provenance_settings;`,
     or `SELECT key_id, status FROM provenance_signing_keys;` for the ML-DSA-65 ones,
     which has a row for each retired key too.
   - From the key's public half:
     `openssl pkey -pubin -in old.pub.pem -outform DER | openssl dgst -sha256`
     prints the 64 hex digits. The `sha256:` prefix is optional in the variable.
2. **If it is the active key, prepare a replacement first.** Create a key
   (`openssl genrsa -traditional -out kiln-provenance.pem 2048`, a PKCS#1 PEM)
   and mount it with `KILN_PROVENANCE_KEY_FILE`, in the same deploy as the
   revocation. Revoking the active key without a replacement leaves the
   instance with nothing to sign with: new fires are served `unsigned`, history
   anchors and version rows are stored unsigned, and the public key answers
   `503`. For an ML-DSA-65 key you mounted, mount the replacement with
   `KILN_PROVENANCE_ML_DSA_KEY_FILE`
   ([how](#mount-an-ml-dsa-65-key-of-your-own)). Kiln doesn't make another one
   in its place by itself.
3. **List the id in `KILN_PROVENANCE_REVOKED_KEY_IDS`.** Separate several ids
   with commas or whitespace. Case and surrounding space don't matter, and a
   repeated id counts once:

   ```bash
   KILN_PROVENANCE_KEY_FILE=/run/secrets/kiln-provenance-2026.pem   # the replacement
   KILN_PROVENANCE_REVOKED_KEY_IDS=sha256:4f1c…,sha256:9a07…        # the keys you no longer trust
   ```

   From source, `:revoked_key_ids` takes the same ids. The two lists are a
   union, so the variable can add revocations and never undo one configured in
   source:

   ```elixir
   config :kiln_cms, KilnCMS.Provenance,
     revoked_key_ids: ["sha256:4f1c…"]
   ```
4. **Restart every node.** The variable is read at boot. Afterwards
   `GET /api/provenance/public-key` lists the id in `revoked`, and no entry of
   `keys[]` has it:

   ```json
   {
     "alg": "rsa-sha256",
     "key_id": "sha256:b2d8…",
     "public_key_pem": "…",
     "public_key_b64": "…",
     "keys": [
       { "key_id": "sha256:b2d8…", "alg": "rsa-sha256", "status": "active", "public_key_pem": "…", "public_key_b64": "…" }
     ],
     "additional_keys": [
       { "key_id": "sha256:77e0…", "alg": "ml-dsa-65", "status": "active", "public_key_pem": "…", "public_key_b64": "…" }
     ],
     "revoked": ["sha256:4f1c…"],
     "required_signatures": ["rsa-sha256"]
   }
   ```

   Every document the revoked key signed now reads `unverifiable` with
   `"reason": "revoked_key"` on `GET /api/provenance/verify/:type/:slug`, except
   one that has a valid ML-DSA-65 signature beside a revoked RSA one.
5. **Re-sign published content with the current key.** Re-firing signs each
   artifact again from its source document:

   ```bash
   mix kiln.refire_all                                  # from a checkout
   /app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"   # on a running release
   ```

   Run it after the replacement key is mounted: a fire with no key stores the
   artifact `unsigned`. When the `:firing` queue has drained, the verify
   endpoint reads `verified` with the new `key_id`, and
   `mix kiln.provenance.coverage` shows the share of verifiable artifacts back
   where it was.
6. **Keep the id listed for good.** See [Keep the revocation in place](#keep-the-revocation-in-place).

### If the generated ML-DSA-65 key leaked

Do these in order. You need to be a platform admin, or have a shell on the server, and
be able to change the deployment's environment.

1. **If `SECRET_KEY_BASE` leaked too, change it first** and restart every node on the
   new one ([secrets-rotation.md](secrets-rotation.md#secret_key_base)). The stored key
   can't be read without that secret, so if this key leaked, the secret probably did.
2. **Rotate the key** ([how](#rotate-the-generated-ml-dsa-65-key)), and note the old id.
   Rotating before revoking means there is a key to sign with all along.
3. **Revoke the old id.** Add it to `KILN_PROVENANCE_REVOKED_KEY_IDS` on every node.
4. **Restart every node.** Until a node restarts, it still trusts the old key.
   Afterwards `GET /api/provenance/public-key` lists the old id in `revoked`, and the
   `active` entry of `additional_keys[]` is the new key.
5. **Fire all published content again,** and only now. A node that still runs with an
   old `SECRET_KEY_BASE` can't open the new key and would sign with RSA alone.

   ```bash
   /app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"   # mix kiln.refire_all
   ```

   Between steps 4 and 5, content the old key signed reads `unverifiable` with
   `"reason": "revoked_key"`, although its RSA signature is valid.
6. **Keep the old id listed for good.** The private half is erased from the live row, and
   can still be in backups, in WAL archives and in the table's files until Postgres
   vacuums them. Anyone who can open it can go on signing with it.

If `SECRET_KEY_BASE` leaked, the generated RSA key may have as well. Mount a new one and
revoke the generated one, in the same deploy as step 3
([Move off the generated RSA key](#move-off-the-generated-rsa-key)). With only one of the
two revoked you are not done: a manifest whose RSA key alone is revoked still verifies on
its ML-DSA-65 signature.

### What re-firing can't re-sign

A re-fire signs artifacts again. It can't re-sign the records whose
signature is a statement about the past:

- **History anchors and governance checkpoints** signed with the revoked key
  stay `unverifiable`. The document's page under `/editor/governance` says
  "Signed by a revoked key, so its signatures are no longer checked" instead
  of advising you to register the key. `mix kiln.audit.verify` reports such a
  chain as "signed by a key this instance can't check"; registering the key's
  public half changes nothing, because revocation wins.
- **Version signatures** signed with it read `unknown`, the verdict for a
  signature no key on hand can check.
- **Promoting a content type** (`mix kiln.promote_data`) refuses a document
  whose history anchor the revoked key signed, rather than re-sign that
  history with the current key unseen: `refusing to promote: history anchor …
  for document … is signed by revoked key sha256:…, and is never re-signed
  with the current key. A type whose history holds anchors signed by a
  revoked key can't be promoted.` The promotion rolls back and nothing moves.

### Keep the revocation in place

Nothing un-revokes a key except removing its id from both lists, and then
the key is trusted again: its signatures verify and it is published as
retired. So keep the id listed for as long as anything it signed may exist:

- **after you rotate or unmount the key, or delete its file.** The key `/setup`
  generated stays in the database whatever you mount, and so does each ML-DSA-65 key
  you rotated out. Each is trusted again the moment its id leaves the list.
- **when you roll back.** A release older than the one that added revocation
  ignores `KILN_PROVENANCE_REVOKED_KEY_IDS` and trusts the key again.
- **on every restore and disaster-recovery deployment.** A restored database
  brings the generated key back with it; the deployment it is restored into
  needs the same variable.

A revoked id that names none of the instance's keys (not the active key, a
retired one, the generated one, or an ML-DSA-65 one) logs a warning at each boot:
`The revoked provenance key id sha256:… names none of this instance's keys.
Unless it is a key you have since unmounted, check it for a typo
(KILN_PROVENANCE_REVOKED_KEY_IDS or :revoked_key_ids).` After you unmount or
[forget](#forget-a-retired-key) a revoked key, that warning is expected. Leave the id listed. If a node can't
read the stored ML-DSA-65 keys at boot, the warning says so, because the id may
be one of theirs.

### Caches keep answering for a while

Revocation takes effect on each node as soon as it restarts, but answers
already handed out stay cached for their `max-age`:

- `/api/provenance/public-key` and the manifests: `public, max-age=300`
  (5 minutes).
- `/api/provenance/verify/:type/:slug`: `public, max-age=60`.

A CDN or reverse proxy in front of Kiln may keep them for as long as it is
configured to. Purge `/api/provenance/*` there after the restart, or a
consumer can still be served the old key and an old `verified`.

### Mail signing is not affected

Revocation is about provenance only. A deployment whose provenance signs with
the mail key (`signing_key: :dkim`) and revokes that key's id stops signing
and verifying content with it, while outgoing mail is still DKIM-signed with
the same key. If you no longer trust it for mail either, rotate it at
`/editor/mail` → *Rotate key* and publish the new DNS record
([secrets-rotation.md](secrets-rotation.md)).

### More than one node

Each node reads the variable when it boots. Set it on every node and restart
them all: until a node restarts, it still trusts the key, publishes it, and
answers `verified` for what it signed. The boot warnings and the `503` log
line are written per node.

### What can go wrong

- **The node refuses to boot:** `KILN_PROVENANCE_REVOKED_KEY_IDS: entry 2 is
  not a key id. A key id is "sha256:" and 64 hex digits, as
  /api/provenance/public-key lists it.` An entry is not a key id. It is
  refused rather than ignored, because ignoring it would leave the key you
  meant to revoke trusted. The message gives the entry's position, never its
  text. The source-config version of the error starts
  `KilnCMS.Provenance :revoked_key_ids has 1 entry that is not a key id.`
- **The boot log says `KILN_PROVENANCE_REVOKED_KEY_IDS is set to an
  unrecognized value (","); keeping the configured default.`** The value held
  only separators, so nothing was revoked by it. Set the ids.
- **The boot log says `The provenance signing key sha256:… is revoked, so
  nothing is signed. Mount a new key with KILN_PROVENANCE_KEY_FILE.`** You
  revoked the active key without mounting a replacement. Platform admins see
  the same on the console overview (`/editor/overview`): "Published content is
  served unsigned: the signing key sha256:… is revoked.", with no *Generate*
  button, because a generated key does not replace a revoked one. Until a new
  key is mounted, `/api/provenance/public-key` answers `503` with
  `Retry-After: 300` and what a verifier still needs beside the error (the revoked
  ids, `required_signatures`, and `additional_keys` if they can be read), and each
  versioned write logs `Version row stored UNSIGNED`:

  ```json
  {
    "errors": [
      { "status": "503", "code": "provenance_unavailable", "detail": "Signing key unavailable." }
    ],
    "additional_keys": [ … ],
    "revoked": ["sha256:4f1c…"],
    "required_signatures": ["rsa-sha256"]
  }
  ```
- **The boot log says `The ML-DSA-65 provenance signing key sha256:… is revoked, so
  it signs nothing.`** You revoked it and there is no other. New manifests have an
  RSA signature alone, and with
  [both required](#require-both-signatures) they can't be verified. If Kiln generated
  the key, [rotate it](#rotate-the-generated-ml-dsa-65-key). If you mounted it, mount
  another.
- **The boot log names a revoked id that matches none of the instance's
  keys.** Check it for a typo, or see
  [Keep the revocation in place](#keep-the-revocation-in-place) if you
  unmounted that key.

## AI-generation disclosure

`claim.ai_disclosure` is one of `human` | `ai_assisted` | `ai_generated`. It
defaults to `KilnCMS.Provenance` config, but an editor can set it per-document
by defining an `ai_disclosure` custom field on the content type — its value is
read from `custom_fields` (invalid values normalize to `human`).

**The key can be absent.** A document that holds an `ai_disclosure` value which
may not be shown gets a manifest without `claim.ai_disclosure`: the field is
private, or the field has been deleted and the value is still stored. The
manifest then says nothing, rather than the default, which the document might
contradict. The signature covers the claim as it is, so such a manifest verifies
like any other. Read a missing key as "not stated", never as `human`. To state it
publicly, make the field public, which re-fires the type's published documents.

## How it works

Each surface's manifest is made as it is fired (`KilnCMS.Provenance.sign_fired/4`)
and stored on the artifact row (`published_artifacts.manifest`). Signing costs
one RSA and one ML-DSA-65 signature per surface. Both keys are resolved once per
fire, before the first surface is written, so all of a document's surfaces are
signed alike. The manifest endpoint serves the stored manifest, and
[nothing is signed on request](#content-with-no-manifest). `KilnCMS.Keys.Signing` makes
both kinds of signature.

## How much is signed

The share of published artifacts carrying a verifiable manifest — one per
published document, counted on the `json` surface — is
`KilnCMS.Provenance.coverage/2`:

```bash
mix kiln.provenance.coverage
/app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.coverage(nil, key_ids: :manifest))"
```

"Both signatures" (`both_signed`) is how many would still be verifiable if
[both were required](#require-both-signatures), whether they are or not. Run the
command where the running instance's keys are configured: a key mounted only there
is unknown elsewhere.

It is also emitted every five minutes as `kiln_cms.provenance.coverage.share`
(with `.verifiable`, `.both_signed` and `.total`) telemetry, and exported with the other
metrics when `KILN_METRICS_ENABLED` is on. A manifest whose key this instance
no longer holds, or has revoked, counts as signed but not verifiable. One with
two signatures is judged by [the same rules](#how-the-verdict-is-reached) as its
verdict. No signature is checked for this count, only which keys are named.

The key ids are stored beside each manifest when it is fired
(`published_artifacts.manifest_key_ids`). Artifacts fired before that column
existed are counted from their manifest, so there is nothing to re-fire. After a
rollback, the older release replaces manifests without updating the ids. Once
you upgrade again, the telemetry counts those artifacts by their earlier keys until
they are next fired. The commands above read every manifest instead, which is
slower and always right. Verdicts are not affected.

- `KilnCMS.Provenance` — config + manifest build/verify.
- `KilnCMS.Provenance.Canonical` — deterministic JSON + SHA-256 digest.
- `KilnCMS.Provenance.Signer` — RSA sign/verify + public-key info via `KilnCMS.Keys`.
- `KilnCMS.Provenance.MlDsaKey` — which ML-DSA-65 key signs, what state it is in, and
  rotating or forgetting a generated one.
- `KilnCMS.Provenance.GenerateMlDsaKeyWorker` — generates that key where there is none.
- `KilnCMS.Provenance.Verdict` — what a manifest's signatures add up to.
- `KilnCMS.Provenance.KeyRegistry` — resolves which key verifies a given `key_id`.
- `KilnCMS.Provenance.SigningKey` — the generated ML-DSA-65 keys.
- `KilnCMS.Provenance.StoredKeys` — checks each stored key before anything trusts it.
- `KilnCMSWeb.ProvenanceController` — the public endpoints.
- `KilnCMSWeb.ContentSigningLive` — the console's Content signing page.

## What a verified answer doesn't say

Someone who can write to your database doesn't get your signing key. They can still make
Kiln answer `verified` for something you didn't mean to publish:

- **A change to the document itself.** Kiln signs what the document's row holds when it is
  next fired. If that row was changed in the database, the change is signed like an edit
  made in the console.
- **A document moved to another of your sites.** The manifest doesn't name the site, so a
  document whose row is moved there in the database, with its artifacts, still verifies
  without being fired again.
- **An older version of the same page.** It was signed for that page, so it still
  verifies. `claim.version` and `claim.fired_at` in the answer say which version it is.
- **A manifest from 1.19.0 or earlier, from any document that has or had the same type
  and slug,** for example in another language or on another site. Those manifests name
  only the type, slug and surface. On the `json` surface Kiln still tells them apart,
  because that body carries the document's id.

You can close the last one by no longer trusting the keys that signed those manifests, but
it has a price: history anchors, governance checkpoints and version signatures made with
the old RSA key can't be signed again and stop verifying (see *What re-firing can't
re-sign* above).
Unless you suspect that someone has changed your database, firing everything again and
accepting this limit is usually the better choice. To close it anyway, in this order:

1. [Replace the keys](#key-rotation), both the RSA key and the ML-DSA-65 key if you have
   one. A manifest signed with both still verifies when only its RSA key is revoked, and
   one signed with RSA alone still verifies until that key is.
2. [Fire everything again](#content-with-no-manifest) and wait until none is pending.
   Until the old keys are revoked, content that was not fired again verifies too, so check
   that answers show the new `key_id`.
3. [Revoke the old keys](#revoke-a-key-you-no-longer-trust), both of them.

## Scope & Phase 2

Multi-key verification shipped (see [Key rotation](#key-rotation)). Still open:

- **Signer identity** is a configured string. Tying it to the authenticated
  publisher (per-user keys) is future work.
