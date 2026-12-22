# Archive

Superseded, rejected, and historical documents. The directory mirrors the
structure of `docs/` and grows only when a document is actually archived; it has
no empty placeholder subdirectories.

Archived documents are not current target requirements or implementation plans.
Archiving preserves their original status and content; it does not approve,
reject, or retroactively change a decision, and it does not change the behavior
of existing code. Markdown v3, JSON page v4, and sync v2 describe former storage
layers; new vaults use the journal-only v3 transaction architecture.

## Rules

- Move a document here instead of copying it; no document has two live copies.
- Keep the file name unchanged.
- Add a short archived notice at the top with the reason and, where applicable,
  the current replacement.
- Update incoming links so that historical references keep pointing at the
  historical document, not at its replacement.
- Replaced architectural decisions are archived under `decisions/`; the live
  [decisions catalog](../decisions/README.md) contains only current choices.

## Contents

| Document | Original status | Reason |
|---|---|---|
| [Page file format v1](contracts/page-file-format.md) | Legacy, format version 1 | Replaced in the prototype by [page file format v3](contracts/page-file-format-v3.md) |
| [Page file format v2](contracts/page-file-format-v2.md) | Rejected | Rejected revision; the former prototype used [page file format v3](contracts/page-file-format-v3.md) |
| [Page file format v3](contracts/page-file-format-v3.md) | Accepted for the former Markdown prototype | Replaced for new vaults by [JSON page file format v4](contracts/page-file-format-v4.md), which was later archived when live projections were removed |
| [JSON page file format v4](contracts/page-file-format-v4.md) | Accepted for the former JSON-projection model | Live page files were removed; current storage is defined by [ADR-0016](../decisions/0016-journal-only-modular-monolith.md) and the signed journal |
| [Sync security](contracts/sync-security.md) | Draft | Previous sync model, followed by [sync security v2](contracts/sync-security-v2.md) |
| [Sync security v2](contracts/sync-security-v2.md) | Draft for the former per-page prototype | Replaced for new vaults by [sync security v3](../contracts/sync-security-v3.md) and [sync transactions v3](../contracts/sync-transactions-v3.md) |
| [In-band block metadata](decisions/0002-in-band-block-metadata.md) | Accepted | Replaced by [block-centric JSON storage](../decisions/0011-block-centric-json-storage.md) |
| [Deferred device identity](decisions/0003-no-device-identity-until-sync.md) | Accepted | Deferral no longer applies; current identity is defined by [ADR-0010](../decisions/0010-vault-scoped-user-keys-and-device-registry.md) |
| [Local-first Markdown storage](decisions/0004-local-first-markdown-file-storage.md) | Accepted | Native Markdown is replaced by the block-centric signed journal ([ADR-0011](../decisions/0011-block-centric-json-storage.md), [ADR-0016](../decisions/0016-journal-only-modular-monolith.md)) |
| [User/device key hierarchy](decisions/0007-user-device-identity-and-registry.md) | Accepted | Separate device keys and certificates are not part of the current [user-key model](../decisions/0010-vault-scoped-user-keys-and-device-registry.md) |
| [Witness truncation detection](decisions/0009-witness-truncation-detection.md) | Accepted | Replaced by trusted checkpoints without witnesses ([ADR-0013](decisions/0013-trusted-checkpoints-without-witnesses.md)) and its explicit residual risk; ADR-0013 itself was later archived as superseded when checkpoints were removed entirely |
| [Trusted checkpoints without witnesses](decisions/0013-trusted-checkpoints-without-witnesses.md) | Accepted, then superseded | Checkpoints were removed; full replay from verified local segments is the only bootstrap/catch-up path |
| [Storage measurements 2026-12-14/15](storage-performance-2026-12-15.md) | Historical measurements | Superseded by the current journal-only measurements; retains checkpoint and live-projection results for comparison |
| [Sync security temporary notes](sync-security-notes.tmp.md) | Temporary, non-normative | Unreviewed rollout and implementation notes for the previous sync model |
