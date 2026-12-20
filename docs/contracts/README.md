# Technical contracts

This directory defines data formats and protocol rules that
implementations must agree on. It does not contain user workflows, ADR rationale,
rollout plans, or guides to the current code.

Document approval and implementation coverage are separate. The former
prototype's Markdown v3, sync v2, and live JSON page v4 contracts are retained in
[the archive](../archive/README.md). The following contracts are accepted.
Production for new vaults implements their current file-based scope end to end;
future server/P2P transports are not claimed as implemented coverage.

## Catalog

| Contract | Scope | Document status |
|---|---|---|
| [Sync transactions v3](sync-transactions-v3.md) | Vault-wide state-based transactions, structure, segmented streams, end seals, and recovery | Accepted, format version 3; implemented for new vaults |
| [Sync security v3](sync-security-v3.md) | User keys, permissions, device registries, invitations, rotation, seal signatures, and drift warnings | Accepted, format version 3; implemented for new vaults |
| [Content-addressed blobs v1](content-addressed-blobs-v1.md) | Immutable whole-file attachments, hash identity, publication, delivery, and retention | Accepted, format version 1; implemented for new vaults |

## Contract structure

Use this checklist for new contracts and substantive revisions. Existing section
numbers may be retained to preserve references; a wholesale rewrite is not required.

1. **Identity:** title, document status (`draft`, `accepted`, `deprecated`), and
   format/protocol version, if applicable. Approval status and format version are
   separate concepts; acceptance requires explicit project-owner approval.
2. **Scope:** what is governed, what is excluded, and prerequisite contracts.
3. **Definitions:** terminology and RFC 2119 requirement keywords.
4. **Contract:** schemas, encodings, invariants, algorithms, and error handling,
   with enough detail to test conformance independently of a particular codebase.
5. **Compatibility:** legacy input, version evolution, and migration behavior
   visible to readers or writers. Development rollout schedules do not belong here.
6. **Conformance evidence:** examples, fixtures, or test references. Label
   illustrative placeholders; examples do not override explicit requirements.
7. **References:** related contracts and existing ADRs, without copying their
   decision rationale.

Only accepted requirements take precedence over code within their declared
scope. Draft conflicts need review. Change accepted contracts explicitly rather
than adjusting prose solely to match implementation; follow their versioning
rules for format changes. Moving a document does not change a wire format or
approve a draft.

The earlier storage redesign is recorded in
[STORAGE_REDESIGN_PLAN.md](../../STORAGE_REDESIGN_PLAN.md); its live-projection
sections are historical. The current journal-only implementation sequence and
verification record are in
[JOURNAL_ONLY_ENGINE_PLAN.md](../../JOURNAL_ONLY_ENGINE_PLAN.md). Historical
contracts and superseded decisions are listed in
[the archive](../archive/README.md).
