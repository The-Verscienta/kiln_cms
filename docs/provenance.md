# Cryptographically signed / provenance-verified content

Prove that a piece of content **came from us, unaltered, at version N, disclosed
as human/AI** — a novel trust story for the AI-slop era and for regulated
content ([#340](https://github.com/The-Verscienta/kiln_cms/issues/340); part of
the differentiator cluster, see `docs/differentiator-opportunities.md` #4).

Kiln already fires each published document into **immutable, pre-serialized
artifacts** and already ships an **RSA signing key** (the DKIM key). Provenance
combines the two: a signed hash of the fired artifact bound to a claim about who
signed it and how it was produced.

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
  other stored key). Nothing to configure.
- **A mounted key wins.** `KILN_PROVENANCE_KEY_FILE`, or the
  `KILN_PROVENANCE_PRIVATE_KEY` variable the compiled config names, is used
  whenever it is set, generated key or not. A mounted file that cannot be read
  is an error, never a quiet fall back to the generated key.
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
  signing_key: {:env, %{"var" => "KILN_PROVENANCE_PRIVATE_KEY"}}
```

`signer`, `origin` and `ai_disclosure` are still source-only; they default to
`:site_name`, `:public_base_url` and `:human`, which is a reasonable deployment
on its own.

`signing_key` is resolved through `KilnCMS.Keys` (the same provider mechanism as
DKIM): `:dkim` reuses the mail signing key; `{:env, %{"var" => …}}` and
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
  "signature": { "alg": "rsa-sha256", "key_id": "sha256:…", "value": "…base64…" }
}
```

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
    "revoked": ["sha256:…"]                           ← ids this instance no longer trusts
  }
```

Match a manifest's `signature.key_id` against `keys[]` — that is what keeps
manifests published before a key rotation verifiable (see
[Key rotation](#key-rotation)). `revoked` lists the ids of keys the operator
has revoked, ids only, sorted, and `[]` when there are none. A revoked key is
never in `keys[]`; a consumer that cached one should stop trusting what it
signed (see [Revoke a key you no longer trust](#revoke-a-key-you-no-longer-trust)).
Served with `Cache-Control: public, max-age=300`.

**Is this what was signed?** — the question a reader actually has, answered
for every published document whether it was signed or not:

```
GET /api/provenance/verify/post/my-post?surface=json
→ {
    "status": "verified",            ← or "tampered", "unsigned", "unverifiable"
    "type": "post", "slug": "my-post", "locale": "en", "surface": "json",
    "version": "…", "fired_at": "…", "key_id": "sha256:…",
    "reason": null,                  ← "unknown_key" or "revoked_key" when unverifiable
    "unaltered": true, "authentic": true,
    "claim": { … }
  }
```

The served body is checked against the manifest **stored when it was
fired**:

| `status` | Meaning |
|---|---|
| `verified` | The body hashes to the manifest's hash, and the signature verifies against the key it names |
| `tampered` | Either check fails against a key this instance holds: the body was changed after it was signed, or the manifest was |
| `unsigned` | No manifest was stored: fired before 1.7, or while no key resolved. Fire it again to sign it |
| `unverifiable` | Signed with a key this instance no longer holds, or with one it has revoked; `reason` says which. This is never reported as tampering |

`reason` says why an `unverifiable` artifact could not be checked, and is
`null` for every other status:

| `reason` | Meaning | What to do |
|---|---|---|
| `unknown_key` | The manifest names a key this instance does not hold | Register the key's public half as retired ([Key rotation](#key-rotation)) |
| `revoked_key` | The manifest names a key the operator revoked | Re-fire the document to sign it with the current key ([Revoke a key you no longer trust](#revoke-a-key-you-no-longer-trust)) |
| `null` | Any other status, or a key that could not be resolved for another reason | — |

`reason` is an additive field: `status` keeps its four values, so a client
that reads only `status` is unaffected.

Anonymous, `Cache-Control: public, max-age=60`, and covered by the 1.0 API
contract ([overlay-contract.md](overlay-contract.md)).

**Server-side verify** — the older convenience verdict, which re-derives the
manifest from the live body and so cannot report tampering:

```
GET /api/provenance/post/my-post/verify
→ { "verified": true, "unaltered": true, "authentic": true, "claim": { … } }
```

**When no signing key resolves**, the endpoints that need one (the public
key, a manifest that has to be signed on the spot, and the server-side verify)
answer `503` with the standard error envelope and a fixed sentence:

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
unavailable: …`. The `…/verify/:type/:slug` status endpoint never answers
`503`; it reports `unsigned` or `unverifiable` instead.

## Verifying independently

A consumer (browser, edge cache, air-gapped mirror — see #341/#353) with a copy
of the artifact bytes verifies without trusting our server:

1. Recompute the artifact's canonical hash (`kiln-jcs-v1`: JSON with object keys
   sorted lexicographically, no insignificant whitespace, SHA-256, Base64) and
   check it equals `artifact.hash.value` → **unaltered**.
2. Rebuild the manifest without its `signature`, canonical-encode it, and verify
   `signature.value` (RSASSA-PKCS1-v1_5 / SHA-256) against the public key whose
   `key_id` the manifest names → **authentic**. A `key_id` listed in the public
   key's `revoked` array is not to be trusted, whatever a copy of the key you
   kept says.

Both passing proves the content is exactly what we signed, at the stated version,
with the stated AI disclosure.

## Key rotation

Signatures name the key that made them, and verification resolves *that* key —
never "whatever is signing today". Rotating the signing key would otherwise
blind everything signed before the rotation, which is the opposite of what an
audit trail is for.

**Moving off the generated key needs no step.** Mount a key of your own and
it signs from then on; the key `/setup` generated stays in the database and
`KeyRegistry` lists it as retired, so everything it signed keeps verifying.
The generated key itself has no rotate action: replacing it in place would
blind what it signed. If you no longer trust the generated key, mount a key
of your own and revoke the generated one as well
([Revoke a key you no longer trust](#revoke-a-key-you-no-longer-trust)).

Rotating a key you mounted is the case below. Register the outgoing key's
**public half** — from the environment:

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

- **verifies nothing.** A manifest it signed reads `unverifiable` with
  `"reason": "revoked_key"`, never `verified`.
- **is never published.** It is left out of `keys[]` on
  `/api/provenance/public-key`, and its id is listed in `revoked` instead.
- **never signs.** If it is the active key, nothing is signed until a new key
  is mounted.

That holds however the key is registered: a retired key file, the key
`/setup` generated (which is otherwise trusted as retired once a mounted key
replaces it), or the mounted key itself. You need to be able to change the
deployment's environment and restart it. Nothing in the console revokes a key.

1. **Find the key's id.** An id is `sha256:` and 64 hex digits. Look it up
   in one of these places:
   - `keys[].key_id` on `GET /api/provenance/public-key`, or
     `signature.key_id` in a manifest the key signed.
   - For the key `/setup` generated, run `SELECT key_id FROM provenance_settings;`.
   - From the key's public half:
     `openssl pkey -pubin -in old.pub.pem -outform DER | openssl dgst -sha256`
     prints the 64 hex digits. The `sha256:` prefix is optional in the variable.
2. **If it is the active key, prepare a replacement first.** Create a key
   (`openssl genrsa -traditional -out kiln-provenance.pem 2048`, a PKCS#1 PEM)
   and mount it with `KILN_PROVENANCE_KEY_FILE`, in the same deploy as the
   revocation. Revoking the active key without a replacement leaves the
   instance with nothing to sign with: new fires are served `unsigned`, history
   anchors and version rows are stored unsigned, and the public key answers
   `503`.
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
     "revoked": ["sha256:4f1c…"]
   }
   ```

   Every document the revoked key signed now reads `unverifiable` with
   `"reason": "revoked_key"` on `GET /api/provenance/verify/:type/:slug`.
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

- **after you unmount the key or delete its file.** The key `/setup` generated
  stays in the database whatever you mount, so it is trusted again the moment
  its id leaves the list.
- **when you roll back.** A release older than the one that added revocation
  ignores `KILN_PROVENANCE_REVOKED_KEY_IDS` and trusts the key again.
- **on every restore and disaster-recovery deployment.** A restored database
  brings the generated key back with it; the deployment it is restored into
  needs the same variable.

A revoked id that names none of the instance's keys (not the active key, a
retired one, or the generated one) logs a warning at each boot:
`The revoked provenance key id sha256:… names none of this instance's keys.
Unless it is a key you have since unmounted, check it for a typo
(KILN_PROVENANCE_REVOKED_KEY_IDS or :revoked_key_ids).` After you unmount a
revoked key, that warning is expected. Leave the id listed.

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
  `Retry-After: 300` and the revoked ids beside the error, and each versioned
  write logs `Version row stored UNSIGNED`:

  ```json
  {
    "errors": [
      { "status": "503", "code": "provenance_unavailable", "detail": "Signing key unavailable." }
    ],
    "revoked": ["sha256:4f1c…"]
  }
  ```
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
one RSA signature per surface, with the key resolved once per fire. The
manifest endpoint serves the stored manifest; an artifact fired before 1.7 has
none and gets one derived from its body, as before
(`KilnCMS.Provenance.manifest_for/2`, deterministic: PKCS#1-v1_5 signing over
an immutable body). Signing reuses the DKIM RSA helpers in `KilnCMS.Keys`.

## How much is signed

The share of published artifacts carrying a verifiable manifest — one per
published document, counted on the `json` surface — is
`KilnCMS.Provenance.coverage/1`:

```bash
mix kiln.provenance.coverage
/app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.coverage())"
```

It is also emitted every five minutes as `kiln_cms.provenance.coverage.share`
(with `.verifiable` and `.total`) telemetry, and exported with the other
metrics when `KILN_METRICS_ENABLED` is on. A manifest whose key this instance
no longer holds, or has revoked, counts as signed but not verifiable.

- `KilnCMS.Provenance` — config + manifest build/verify.
- `KilnCMS.Provenance.Canonical` — deterministic JSON + SHA-256 digest.
- `KilnCMS.Provenance.Signer` — RSA sign/verify + public-key info via `KilnCMS.Keys`.
- `KilnCMS.Provenance.KeyRegistry` — resolves which key verifies a given `key_id`.
- `KilnCMSWeb.ProvenanceController` — the public endpoints.

## Scope & Phase 2

Multi-key verification shipped (see [Key rotation](#key-rotation)). Still open:

- **Signer identity** is a configured string. Tying it to the authenticated
  publisher (per-user keys) is future work.
