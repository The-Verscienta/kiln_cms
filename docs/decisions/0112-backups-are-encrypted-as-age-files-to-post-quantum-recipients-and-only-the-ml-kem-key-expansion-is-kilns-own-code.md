# 0112. Backups are encrypted as age files to post-quantum recipients, and only the ML-KEM key expansion is Kiln's own code

- **Status** — accepted (2026-12-13). Amends one point of
  [ADR 0109](0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md)
  (decision 3, and the "pure-Elixir ML-KEM" bullet under Rejected), as
  **The one exception to ADR 0109** below says; 0109 stands otherwise.
- **References** — [#2224](https://github.com/The-Verscienta/kiln_cms/issues/2224)
  (at-rest encryption of backup artifacts) and
  [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) (its
  post-quantum recipient mode), both still open: this record and its first
  slice do not finish either. The plan they belong to,
  [docs/plans/2026-12-11-post-quantum-cryptography.md](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/plans/2026-12-11-post-quantum-cryptography.md)
  (Phase 2.1). The specifications, read for this record rather than recalled:
  - the age format, [c2sp.org/age](https://c2sp.org/age)
    ([age-encryption.org/v1](https://age-encryption.org/v1)), editor's copy
    `C2SP/C2SP` `age.md`: the header, the header MAC, the STREAM payload, and
    the "MLKEM768-X25519 (i.e. X-Wing) hybrid post-quantum recipient type"
    with its `mlkem768x25519` stanza;
  - [draft-ietf-hpke-pq-03](https://datatracker.ietf.org/doc/html/draft-ietf-hpke-pq-03)
    §4 and its reference, [filippo.io/hpke](https://filippo.io/hpke-pq)
    (`pq.go`), for the MLKEM768-X25519 KEM (`0x647a`): the seed expansion,
    the key and ciphertext layout and the shared-secret combiner;
  - [RFC 9180](https://www.rfc-editor.org/rfc/rfc9180.html) §5.1 and §6.1,
    HPKE's base-mode key schedule and SealBase/OpenBase;
  - [FIPS 203](https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.203.pdf),
    ML-KEM, Algorithms 5, 7–9, 11–13 and 16 (`KeyGen_internal`);
  - [BIP 173](https://github.com/bitcoin/bips/blob/master/bip-0173.mediawiki),
    Bech32, without its length limit, as age uses it;
  - the [C2SP CCTV age test kit](https://github.com/C2SP/CCTV/tree/main/age)
    at commit `4448f2097b`, committed under
    `test/support/fixtures/age_testkit`.
- **Amended** (2026-12-16, [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824)):
  readers ship before producers, and `age` is a requirement of the host
  that runs `backup.sh` and `restore.sh`, not a pin in the image. See
  **The next slices**.
- **Amended** (2026-12-17, [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824)):
  the producers landed (**The next slices**, item 1): every new backup is
  encrypted when a key or recipient is set.
- **Changelog** — the release that ships the first slice, under Added. It
  encrypts nothing yet.

## The problem

A database dump is the whole data set in one file: every account, every
draft, every form submission. Kiln writes it, and the media archive, in
plaintext to `BACKUP_DIR` and copies it off-site. Only an operator who
configured an rclone `crypt` remote gets encryption at rest, and only
off-site. For sites that keep health records, a backup has to stay
confidential for longer than today's public-key cryptography may hold, so
recorded backups are exactly the "harvest now, decrypt later" target ADR 0109
describes.

Two constraints come from the owner and the issues:

- A backup must be restorable **without Kiln**: on a bare machine, after the
  server is gone, with standard tools.
- The node that writes backups should be able to hold only a **public** key
  (#3824), so a compromised node can't read the backups it already wrote.
  The owner also wants a mode where the node holds the key, so that it can
  verify and restore its own backups.

## Decision

1. **The format is age v1.** An encrypted artifact is a standard age file:
   the textual header (`age-encryption.org/v1`, one stanza per recipient, an
   HMAC-SHA-256 over the header), then the STREAM payload: a 16-byte nonce
   and 64 KiB ChaCha20-Poly1305 chunks with a big-endian counter and a
   last-chunk flag. Stock `age` 1.3 or later decrypts what Kiln writes
   (`age -d -i key.txt`), and Kiln decrypts what `age -r age1pq1…` writes.
   No Kiln-specific header, suffix or wrapper is inside the file.

2. **The only recipient type is age's native post-quantum one,
   `mlkem768x25519`.** The file key is sealed with HPKE base mode over
   MLKEM768-X25519 (X-Wing), HKDF-SHA256 and ChaCha20Poly1305, with the info
   string `age-encryption.org/mlkem768x25519`. An identity is 32 random
   bytes, Bech32 `AGE-SECRET-KEY-PQ-1…`. SHAKE256 expands it to the ML-KEM-768
   seed `d ‖ z` and an X25519 key. A recipient is the 1216-byte public key,
   Bech32 `age1pq1…`. Kiln writes no classical X25519 or passphrase stanza,
   and the age spec says a file encrypted to a post-quantum recipient should
   not also be encrypted to a classical one.

3. **Two modes, one stanza type.**
   - **Recipient mode**: `BACKUP_ENCRYPTION_RECIPIENT` or `_FILE` holds one
     or more `age1pq1…` recipients. The node can encrypt and can't decrypt.
   - **Key mode**: `BACKUP_ENCRYPTION_KEY` or `_FILE` holds an identity. The
     node derives its recipient, so it can encrypt, verify and restore.
     Recipients set beside it get every backup too: one stanza each, any one
     identity decrypts. An offline key set this way keeps the backups
     readable if the node and its key are lost.

   *Amended (2026-12-23):* this record first recommended key mode with an
   offline recipient. The recommendation is now by priority, and the setup
   page and the guide lead with the first. This is Kiln's own architectural
   decision: security is its first design priority, and a backup holds
   everything the site does.
   - **Maximum security (recommended): recipient mode**, with the key kept
     offline and a second copy of it. A compromised node can't read old
     backups, which is the property #3824 asked for.
   - **Operational simplicity: key mode with an offline recipient.** The node
     checks and restores its own backups, and a compromised node can read
     them.

   *The trade-off accepted is verification.* In recipient mode the node
   checks a dump with `pg_restore --list` before encrypting it, and the
   encrypted files' checksums afterwards. It can't show that a finished
   backup decrypts, or that the operator still holds the right key. That
   takes a regular check with the offline key on a separate machine, which
   Kiln can neither run nor confirm. A site that won't do it is better
   served by key mode than by backups nobody has opened.

   Both write the same stanza, so a backup does not record which mode wrote
   it. Key mode gives up #3824's property that a compromised node can't read
   old backups: a node holding the key can. The Settings tab and the guide
   say so. Recipient mode keeps the property.

4. **Keys come from the environment only, and the secret is never in
   application config.** The four variables are read once at boot by
   `KilnCMS.Backups.Crypt.Config.read/2`. A variable and its `_FILE` twin
   may not both be set. In key mode the application environment holds the
   derived recipients, the key id and *where* the key is (`{:env, …}` or
   `{:file, …}`, the shape `KilnCMS.Keys.Providers` reads). It does not hold
   the key itself. `KilnCMS.Backups.Crypt.Config.identity/0` reads the key again at use, and
   refuses one that no longer matches the key id the node booted with. No
   database column, no migration, and no key is ever shown: the Settings tab
   shows "Set" and the key ids.

5. **A value that can't be used stops the boot.** Every other backup
   variable keeps its default and warns. Here the default is "not
   encrypted", so falling back to it would write plaintext for an operator
   who asked for encryption. The boot refuses a malformed value, an
   unreadable file, a variable set together with its `_FILE` twin, and a node
   whose `:crypto` has no ML-KEM-768 (`KilnCMS.Crypto.Capabilities`). The
   error names the variable and never repeats its value. These variables are
   never read through `KilnCMS.Config.Env`, whose warnings carry the raw
   value. The same check runs on every encrypt and decrypt
   (`KilnCMS.Backups.Crypt.available?/0`): there is no fallback to a
   classical recipient.

6. **The key id is `sha256:` and the SHA-256 of the canonical recipient
   string.** The canonical string is the lowercase `age1pq1…`, with no
   surrounding space. This is the same `sha256:` form Kiln's provenance key
   ids use. Hashing the string rather than the raw key bytes lets
   `restore.sh` compute it as `printf %s "$recipient" | sha256sum`. The
   manifest will record the full id, an additive field. The UI shows its
   first 16 hex characters. The id is public: it names the key a backup
   needs, and nothing about the key can be learned from it.

7. **Streaming in bounded memory, and nothing released unverified.**
   `KilnCMS.Backups.Crypt.encrypt/2` and `decrypt/2` turn an enumerable into
   a lazy stream. Input is cut into pieces of at most 64 KiB, so a step holds
   about two chunks whatever the caller's element size. A chunk is emitted
   only after its tag verifies. A stream that ends without a valid final
   chunk, or has data after it, fails with `:payload`. `decrypt_file/3`
   writes through a temporary file and renames it only after a full write
   and sync. The file sits in a directory made private (0700) before the
   file exists, so no other local user can open it mid-write. Any failure
   the process sees deletes it, so no partial plaintext is left behind. A
   killed process or a crashed node can still leave a `.<name>.….partial`
   directory beside the destination; the readers slice sweeps those before
   it restores. Errors are `KilnCMS.Backups.Crypt.Error` with
   the age test kit's classes: `:header`, `:no_match`, `:hmac`, `:payload`,
   plus `:invalid_recipient` and `:unavailable`.

8. **Losing the key loses the backup.** Nothing in Kiln can recover it, and
   no copy of it is kept anywhere Kiln writes. The guide says this before it
   says how to set a key.

## The one exception to ADR 0109

ADR 0109's decision 3 says Kiln "does not implement a primitive". Its
Rejected list names "a pure-Elixir ML-KEM". This record makes one narrow
exception, because key mode can't work without it:

- **What OTP can't do.** OTP 29's `:crypto.generate_key(:mlkem768, [], key)`
  imports only the 2400-byte *expanded* decapsulation key
  (`EVP_PKEY_new_raw_private_key`). It refuses the 64-byte seed, a 32-byte
  seed and `{:seed, s}`, and so does `decapsulate_key/3`. An age identity is
  a seed. There is no route through OTP from an age identity to a usable
  key. Checked on OTP 29.1.2 with OpenSSL 4.1.0.
- **What Kiln implements.** `KilnCMS.Backups.Crypt.MLKEM768.key_gen/2`,
  FIPS 203 `ML-KEM.KeyGen_internal(d, z)`, about 150 lines. Its only
  primitives are `:crypto`'s SHA3-512, SHA3-256, SHAKE128 and SHAKE256.
  Encapsulation and decapsulation stay in OTP. So do X25519, HKDF, HMAC and
  ChaCha20-Poly1305.
- **Why that is acceptable.** Key generation is deterministic and runs once
  per identity, on the operator's own key, never on input an attacker
  chooses. A wrong implementation can't decrypt anything, so it fails
  closed, and it is proven three ways:
  - it turns the age spec's example identity into the spec's exact example
    recipient;
  - all 18 post-quantum CCTV vectors decrypt (or refuse) as the reference
    implementation does;
  - OpenSSL re-checks `H(ek)` when it imports the expanded key.

  `parse_identity/1` also seals and opens a probe with every key it parses,
  so a key that would fail does so at boot, not at the first restore.
- **What it costs.** The expansion is not constant-time: it runs on the BEAM
  with ordinary integers, so its timing depends on the secret seed. The
  exposure is local to the node that holds the key, during a computation
  that node runs on its own schedule (the threat model records it as a
  residual). In recipient mode the code never runs on a secret: the node has
  no identity.
- **When it goes.** It goes once OTP's ML-KEM imports a seed. The NIF
  already carries the strings for it; Kiln should ask upstream. Then
  `MLKEM768` is deleted and `XWing.derive/1` hands the seed to OTP.

Recipient mode needs none of it: the 1184-byte encapsulation key goes
straight from the recipient to `:crypto.encapsulate_key/2`.

## Rejected

- **A Kiln-specific format** (AES-256-GCM chunks under a Kiln header, the
  plan's first sketch). It can't be restored without Kiln, it is a format
  with one implementation, and it would need its own spec, vectors and
  outside review. The plan itself asked for age to be evaluated first.
- **Shelling out to an `age` binary from the app.** The binary is not in the
  image yet; pinning it is a later slice, for `backup.sh` and `restore.sh`.
  The in-app producers must not depend on a binary when OTP has every
  primitive. *Amended (2026-12-16):* it stays out of the image. The image
  runs neither script, so `age` is a requirement of the host that runs them
  (**The next slices**, item 2).
- **age's X25519 recipients.** They are not quantum-safe, which #3824
  exists to fix.
- **Operators supplying the expanded 2400-byte key** to avoid key
  generation. That is not an age identity, `age` can't use it, and it breaks
  "restore without Kiln".
- **Warning and continuing without encryption on a bad value.** That is the
  convention for every other backup variable, but here it fails open.
- **Keeping the identity in application config.** Application config is
  readable from a remote console and ends up in dumps of it. Resolving the
  key at use is how the provenance signing key works already.

## The next slices

This record covers the whole feature. The first slice ships the format
(`KilnCMS.Backups.Crypt` and its submodules), the configuration, the
Settings rows and this record. It encrypts nothing. Still to come:

*Amended (2026-12-16):* **readers before producers.** The owner's decision
on #3824 is that the readers (item 2) ship before any producer (item 1), so
that every release that can write an `.age` backup can also read one back,
and a rollback never lands on a release that can't. Item 2 therefore lands
first, in two changes in the same release: the shell readers, then the
in-app ones.

1. **Producers and the shell scripts, together.** The owner's decision on
   #2224 is that `backup.sh` and the app encrypt every artifact at creation
   in the same change, with checksums over the ciphertext. So this slice
   lands as one change:
   - the database dump (`KilnCMS.Backups.Steps`), the media parts
     (`KilnCMS.Backups.MediaArchive`) and the pre-migrate and pre-operation
     backups (`KilnCMS.Backups.Before`);
   - `scripts/backup.sh`, with `age` 1.3 or later pinned in the Dockerfile
     the way rclone is. *Amended (2026-12-16):* not in the Dockerfile. The
     image runs neither `backup.sh` nor `restore.sh` (cron and restores run
     the host's copy), and Debian trixie's `age` package is 1.2.1, which
     has no post-quantum keys. `age` 1.3 or later is a requirement of the
     host that runs the scripts, which check for it with a post-quantum
     round trip before they decrypt.

   The producer workers are registered for argument scrubbing
   (`KilnCMS.SentryFilter`).

   **Groundwork, landed ahead of it (part of #3824):** the names and the
   manifest fields, read everywhere. An encrypted file is its plaintext name
   with `.age` appended (`kiln-db-<stamp>.dump.age`, partials
   `….age.partial`; sidecar names unchanged, their lines list the `.age`
   names). `KilnCMS.Backups.Artifact` parses them and holds `encrypted?`
   and a sorted `key_ids` list (full `sha256:` ids); manifest entries carry
   `"encrypted"` and `"key_ids"`. Retention, `backup.sh prune` and the
   abandoned-partial cleanup treat `.age` files as members of their stamp's
   unit; a unit holding both plaintext and `.age` data files is complete
   when either copy is whole on its own;
   off-site retention deletes only files matching what the run sent. Verify
   checks an encrypted dump's digest and skips its listing (`encrypted`).
   The in-app restore preflight and `restore.sh` refuse encrypted files with
   the `age -d` command to decrypt them. No producer writes `.age` yet, and
   nothing decrypts. So this slice keeps the pinned `age`, the producers
   and `backup.sh` encrypting.

   *Amended (2026-12-17): landed*, after both readers, in the release that
   ships them. What was built, where it differs from the text above:
   - **One decision per run.** A backup's start step reads the setting once
     (`KilnCMS.Backups.Crypt.Config.decision/0`) and records the
     recipients' public `age1pq1…` strings and key ids in the run's
     `state.json`. Every later step seals to what is recorded there, on
     whichever node runs it. A resume under a changed setting (on, off,
     other keys) is refused rather than rebuilt, so a stamp never holds
     plaintext and `.age` data files of one backup, or two key sets. The
     pre-migrate backup decides the same way, and reuses a recent dump only
     when it matches.
   - **Seal after the check.** `pg_dump` and `tar` still write a plaintext
     file, created owner-only before they start, which is checked
     (`pg_restore --list`, `tar -tzf`) and then sealed into the `.age`
     name's own partial (`KilnCMS.Backups.Seal`), its size checked against
     the plaintext's, and only then is the plaintext removed and the `.age`
     file renamed into place. A dump to a pipe has no data offsets, so
     `pg_restore -j` couldn't restore it in parallel. Checksums, sidecar
     lines and the manifest's `encrypted` and `key_ids` are of the
     ciphertext.
   - **Fail closed, not retried.** Configured but not usable (no
     ML-KEM-768, recipients that don't parse, more than 16) fails the
     backup at its start; a failed seal fails its step without a retry.
     Nothing falls back to plaintext. The 16-key cap, the most key ids an
     artifact records, is also checked at boot, where it tightens the
     variables the first slice shipped.
   - **`backup.sh`** reads the same four variables with the app's parsing
     rules, checks `age` 1.3 or later up front with a post-quantum round
     trip, hands the recipients to `age -R` through a pipe and the key only
     to `age-keygen -y`'s standard input. A host that drops its settings
     after encrypting is not refused: its next backups are plaintext. A
     guard for that was considered and left out.
   - **Scrubbing.** Rather than registering the producer workers for
     argument scrubbing (their arguments hold nothing private),
     `KilnCMS.Jobs.PrivateArgs.frames_private?/1` names
     `KilnCMS.Backups.StepWorker`, and `KilnCMS.SentryFilter` drops its
     stack frames' variables, which can hold the plaintext being sealed.
   - **Older nodes.** Every step of an encrypted backup after its start is
     queued as `sealed:<step>` (`KilnCMS.Backups.JobStep`); the lock row
     keeps the plain step. A release from before this one doesn't know the
     name, so its unknown-step guard (#2225) snoozes such a job and then
     cancels it, writing nothing, instead of running it in plaintext. A step
     whose job name and `state.json` disagree on encryption fails the
     backup.
   - **Residual.** A node on an older release ignores the setting for the
     backups it starts or resumes itself; so does a rollback to 1.17.x with
     the setting kept. Operators turn encryption on once every node runs a
     release that encrypts, and don't resume an encrypted backup from an
     older node.
2. **Readers.** `KilnCMS.Backups.Verify` decrypts and checks the dump in key
   mode, and says it can't in recipient mode. Before decrypting, it removes
   stale `.….partial` directories a killed run left. The in-app restore,
   `restore.sh` and the backup CLI decrypt. Unencrypted chains keep
   restoring.

   *Amended (2026-12-16):* there is no in-app restore. The readers are
   Verify (`bin/backup verify`), the restore preflight
   (`bin/backup preflight`), `scripts/restore.sh` (`db`, `drill`, `media`)
   and `scripts/backup.sh verify`. The shell readers landed first: they
   stream through the host's `age` (the key from `RESTORE_IDENTITY_FILE`, or
   the node's own `BACKUP_ENCRYPTION_KEY_FILE` / `BACKUP_ENCRYPTION_KEY`),
   decrypt each file once into nothing to authenticate all of it before
   anything reads it, and write no decrypted copy to disk. `age` is a host
   requirement for them, not an image pin (item 1). The in-app readers
   decrypt with `KilnCMS.Backups.Crypt` in a change of their own.

   The in-app readers followed in the same release: Verify and the
   preflight take `--identity-file PATH`, or else the node's key in key
   mode, and need no `age` on the host. They follow the shell readers'
   order: each file is decrypted in full into nothing first, which
   authenticates every chunk, and only then read. A dump's plaintext is
   then streamed into `pg_restore`'s standard input
   (`KilnCMS.Backups.Restore.Reader.read_stdin/4`), never into a scratch
   file, so the preflight keeps its promise that it opens nothing for
   writing, and `pg_restore` keeps its file size limit of 0. The cost is a
   second decryption pass per read: from a pipe `pg_restore` can't seek, so
   reading the migration versions decrypts most of the dump again. Media
   parts are authenticated only, not listed. A key that was asked for but
   can't decrypt (no ML-KEM-768, a configured key that can't be read now)
   fails Verify and blocks the preflight rather than being skipped.
3. **Setup.** A setup step generates a key, shows it once, asks the operator
   to confirm they saved it, and explains recipient mode with an offline key.
   Also `docs/secrets-rotation.md`: rotating means a new recipient for new
   backups, and old backups keep needing the old key.

   *Amended (2026-12-23): landed*, as the **Encryption** step of the backup
   setup page (`KilnCMSWeb.BackupSetupLive`), before First backup. What was
   built, where it adds to the text above:
   - **Offline first, public key only.** The step leads with `age-keygen -pq` on another
     machine, checks the pasted recipient, and shows how to set that recipient
     alone (decision 3, as amended). Generating on the page is the
     second choice, because that key crosses the server's memory and the
     admin's browser (the threat model records it as a residual). It is
     refused while the console shares an origin, and not offered on a node
     without ML-KEM-768.
   - **Shown once, stored nowhere.** The page drops the key when the admin
     confirms they saved it, and the confirmation is tied to that key's id,
     so a tick for one key can't confirm the one that replaced it. The
     browser builds the download itself; no route serves it.
   - **Recommended, never required.** Encryption off doesn't hold setup up,
     and the overview doesn't ask about it. The step is done when the node
     serving the page runs with a key or a recipient; it doesn't check the
     other nodes.
   - **Still configured only by environment variables.** The page says what to
     set, by the node's current mode, and stores no recipient.
   - **No key generator on Kiln's command line.** `age-keygen -pq` is the
     offline path, and restoring with `scripts/restore.sh` needs `age`
     anyway.
4. **CI with ML-KEM.** CI's OTP is built against OpenSSL 3.0, so the
   post-quantum tests skip there with that reason. A job on an OTP built
   against OpenSSL 3.5 or later (the release image's base) has to run them,
   and fail when `:mlkem768` is missing rather than skip.
   *Amended (2026-12-17):* the `ml_kem` job in `ci.yml` (#3851). It runs in
   the release's own builder, `hexpm/elixir` on Debian trixie (OpenSSL 3.5),
   with the tag read from the Dockerfile's ARGs, so it tests what the
   release runs. It checks `:crypto.supports(:kems)` before compiling, and
   `KILN_REQUIRE_ML_KEM=1` makes `test/test_helper.exs` refuse to start a
   run without ML-KEM-768. The other jobs keep the fakes. It isn't a
   required check yet, like the other container jobs. The round trips
   through a real `age` binary still skip there: Debian's `age` is 1.2.1.

## Consequences

- An operator can restore a Kiln backup with `age` alone, and the format is
  checked against the reference test vectors on every run that has ML-KEM.
- A node can't start with a broken encryption setting, at the cost of a boot
  failure for a setting that, in the first slice, protects nothing yet.
- Losing the only copy of the key makes every backup encrypted to it
  unrecoverable, so keep a second copy of an offline key. (This first
  recommended key mode with an offline recipient; decision 3's amendment
  replaces that.)
- Kiln carries one piece of its own cryptographic code until OTP imports
  ML-KEM seeds.
