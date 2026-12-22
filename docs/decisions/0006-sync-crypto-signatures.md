# 0006: Ed25519 Signatures for Sync Security

## Context

The shared sync folder is untrusted transport. Access to it must not let a party
forge another user's contributions or cause unauthenticated changes to enter
merge decisions. Verification must work locally without an authentication server.

The storage model uses vault-wide transaction streams rather than per-page entry
logs. Authentication therefore belongs to immutable or replaceable segment seals,
not to individual block operations or page paths.

## Decision

Sign every segment seal with Ed25519 and verify signatures before applying the
covered state. A segment seal covers the exact bytes before it: the signing
input is `UTF8("noetec.segment.v3\0") || exact transaction prefix bytes`, never
a re-serialization of the seal object and never Unicode-normalized. The stored
seal is minimal — `kind`, `format`, `version`, `signature`; the stream, segment,
sequence range, and covered length are bound by the signature over the exact
bytes and are computed from the verified content, the file name, and the
reader's context instead of being restated (and normalized) as seal fields.
Page paths are not signed and have no effect on stream identity.

Active segments have one replaceable end seal; sealed segments have one
immutable end seal, and the seal bytes are THE SAME for both roles — closing a
segment publishes the same bytes and signature under the sealed name without
re-signing, a legal same-sequence role change, not a fork. There is no
`previousSegmentHash` chain and no raw file-hash identity: order between
segments is proven by the stream identity plus contiguous signed sequence
ranges. Individual transactions and blocks do not require separate signatures
because one user key signs the entire device stream segment.

Private keys remain in protected local storage and are never published to the
shared folder. The [user-key and registry decision](0010-vault-scoped-user-keys-and-device-registry.md)
defines the signing subject and authorization boundary. A valid signature alone
does not authorize participation.

The [sync security contract](../contracts/sync-security-v3.md) defines signing
inputs, encodings, verification, and failure handling. There is no unsigned or
legacy acceptance mode.

## Status

Accepted and implemented for new vaults (the detailed sync security v3 contract
is accepted; sync v2 is archived).

## Consequences

- Signed segments are tamper-evident and attributable to a user-key holder, not
  provably to a physical device.
- Signing and verification work offline without changing the transport topology.
- Closed segments require one signature verification rather than one per entry.
- An invalid active seal suspends acceptance of that active segment; a durable
  local outbox is required for owner recovery.
- Signatures do not provide content confidentiality, delivery, freshness, complete
  history, or protection against deletion and rollback.

## Alternatives considered

- **Transport access alone** — does not authenticate contributions.
- **One symmetric secret for all users** — any holder could forge another user's
  contributions.
- **Sign every transaction** — permits independent transaction verification but
  duplicates signatures within a single-owner segment.
- **Sign the page projection** — authenticates only one snapshot, not the atomic
  vault-wide saved history.
- **Mandatory authentication server** — adds infrastructure and online dependence
  that local verification does not require.
- **Collective consensus** — adds coordination and complexity beyond the chosen
  authorization and trust model.
