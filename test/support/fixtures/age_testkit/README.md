# age test kit vectors (C2SP CCTV)

Copied unchanged from <https://github.com/C2SP/CCTV/tree/main/age/testdata> at
commit `4448f2097b2daa812c91a26141f9f36c2096b9ca` (2026-08-29), for
`test/kiln_cms/backups/crypt_testkit_test.exs` (#2224, ADR 0112).

Kept: every `hybrid_*` vector (the `mlkem768x25519` recipient type Kiln
uses) and the header, stanza, HMAC, payload (`stream_*`) and `x25519*`
vectors, which exercise the format with X25519 identities (run with a
test-only X25519 unwrapper). Left out: the `armor_*` vectors (Kiln writes
binary age files only) and the `scrypt*` vectors (no passphrase mode).

The file format is in the upstream `age/README.md`. License: 0BSD, CC0 1.0
or the Unlicense, at your choice; Copyright (c) 2022 The age Authors.
`.gitattributes` here keeps git from rewriting their line endings: the
`header_crlf` vector depends on its CRLF.

`spec_example_recipient.txt` is not from CCTV: it is the example `age1pq1…`
recipient printed in the age specification itself (c2sp.org/age, the
MLKEM768-X25519 recipient type), which the spec's example identity
`AGE-SECRET-KEY-PQ-1XX76…` must derive.
