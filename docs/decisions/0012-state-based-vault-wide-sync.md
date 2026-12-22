# 0012: State-Based Vault-Wide Transactions and Segment Seals

## Context

Per-page streams cannot express a cross-page move and its reference updates as one
signed atomic unit. They also multiply files by pages and devices. A state-based
model is attractive for small blocks, but whole-block last-writer-wins loses
independent edits to different fields, and HLC alone does not establish causality.

Automatic three-way content merging also needs historical base values and a merge
version model that is independent of delivery order. The project chooses explicit
user resolution instead of adding that machinery to the first version.

## Decision

Record one atomic save transaction per logical save in a vault-wide stream
identified by `(userId, deviceId)`. Only that stream's owner writes it. A
transaction has a consecutive sequence and may affect several blocks and pages;
it does not globally serialize the vault.

Version creation, content, type, individual property values, and placements
independently. Each changed value carries its complete new state, a version, and
base versions. Unchanged fields do not receive new versions. HLC provides
deterministic tie-breaking, not proof of causality.

Concurrent content is always retained as a conflict. The user resolves it through
an ordinary transaction whose base identifies every resolved version. Exact-value
equivalence suppresses redundant visible conflicts and is retained so descendants
of equivalent versions behave identically. Different concurrent values create a
new conflict rather than an automatic merge.

Independent structural changes merge only when unambiguous. Concurrent placements
of one block, cycles, delete/modify, delete/move, and concurrent additions inside
a deleted subtree produce structural conflicts. Explicit resolutions cover all
resolved structural versions. String fractional order keys and transaction IDs
provide deterministic sibling ordering; floats are not used.

Creation establishes global identity and initial type/state. Type conversion
preserves identity and is versioned with conflict semantics. Copying assigns fresh
IDs. Deletion retires one block per delete change; a subtree is deleted by
independent per-block changes inside one transaction. A tombstone keeps every
competing delete version of the block, and a resolution that keeps the block
alive must cover each one; a delete concurrent with such a resolution keeps
the retirement contested until explicitly resolved. Different creation
state for the same global ID is an identity conflict, never an implicit
rename.

Unsaved editing remains attached to the value version at which editing started.
Incoming saved changes do not rebase that unsaved branch. On save, changed fields
are compared from the original base: independent fields merge, equal concurrent
values are equivalent, and differing concurrent values conflict. Editor actions
that create blocks carry the created IDs so replay is deterministic.

Split each stream into an active segment and immutable sealed segments. Every
segment contains transactions and exactly one minimal canonically serialized
Ed25519 seal at its end. The stored seal carries nothing but
`kind`/`format`/`version`/`signature`: stream identity comes from the verified
transactions and the directory, segment identity and the active/sealed role
from the file name, and the sequence range and covered length from the
verified content. The signing input is the domain prefix plus the exact
covered transaction bytes — never a re-serialization of the seal and never an
NFC-normalized form. There is no `previousSegmentHash` chain: order is proven
by the stream and the contiguous signed sequence ranges. Page paths and
per-block signatures are not used.

Appending to an active segment logically replaces its previous seal with a new
transaction and new seal. Partial suffix writes and partial transport delivery
are expected failure modes. A durable local outbox allows the owner to reproduce
the exact transaction bytes and republish the segment. Readers reject an invalid
active segment without modifying its source or regressing local state.

Closing an active segment (active→sealed finalization) is a publication step
only: the sealed file carries THE SAME bytes and the SAME signature for one
logical prefix, so it is a role change of the file name, never a re-sign and
never a fork. Other same-sequence changes to the covered content are forks.

The derived index may cache remote stream positions for efficiency and regression
checks while that cache exists. It is not independent trusted state and may be
deleted. The owner's last sequence and head are irreplaceable local writer state
outside the derived index. Loss of that writer state requires a new device ID and
a new stream.

Detailed rules live in the [transaction contract](../contracts/sync-transactions-v3.md)
and [security contract](../contracts/sync-security-v3.md).

## Status

Accepted and implemented for new vaults. The detailed v3 contracts are
accepted; the earlier v2 sync model and Markdown v3 storage are archived, with
no migration path. The simplification refactorings adopted after the initial
rollout (checkpoints removed, independent per-block tombstones, minimal
exact-byte seals, compact merge-state, warm-restart cache) are recorded in
[the storage redesign plan](../../STORAGE_REDESIGN_PLAN.md) and its archived
decisions.

## Consequences

- Cross-page changes have one atomic signed history boundary independent of paths.
- Independent property edits merge without whole-block overwrite.
- Saved content merge does not depend on delivery order or historical three-way
  base reconstruction.
- Conflict resolution is explicit saved user work, not a user-visible branch.
- Unsaved edits retain their original causal base during remote synchronization.
- One end seal minimizes closed-segment verification overhead. Active-tail recovery
  remains important because a torn active segment is temporarily unverifiable.
- Ordinary finalization is a same-bytes publication step, never a same-sequence
  fork signal.
- Full history is retained in v1. Remote cursor loss after cache deletion is an
  accepted reset; old own-stream sequence numbers are never reused.
- Merge-state is compact working state, not a second history: it keeps current
  values/heads plus causal metadata (bases, equivalence, tombstones,
  transaction summaries with a content hash for fork detection). Covered
  versions drop their value payloads and applied transactions drop their
  changes — the verified journal is the only full history. The causal
  metadata DAG still grows with history; the compaction bounds payloads, not
  causality. Merge classification never needs an evicted value.

## Alternatives considered

- **Per-page streams** — isolate page history but cannot provide the required
  cross-page atomicity and create many streams.
- **Whole-block LWW** — simple but loses independent field edits.
- **Automatic three-way content merge** — can assist the user visually, but making
  it authoritative requires merge versions, historical bases, and N-way semantics.
- **Operation-based text patches** — reduces payload size but retains diff and
  reconstruction complexity.
- **A signature on every transaction** — supports independent verification but
  duplicates signatures within a single-owner segment.
- **Intermediate seals after every active transaction** — preserves verified
  prefixes but adds persistent seals; the selected model uses one replaceable seal.
- **Trusted cursors outside the cache for every remote stream** — would preserve
  rollback detection after cache deletion but adds a second security-state store;
  the project accepts reset semantics instead.
- **A third-party binary CRDT document** — does not replace the saved-history and
  authorship model and adds a native document dependency.
