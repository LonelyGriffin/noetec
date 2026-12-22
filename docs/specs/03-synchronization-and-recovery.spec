# Synchronization and Recovery

**Status: accepted specification; implemented for new vaults (sync v2 behavior is archived).**

This specification defines observable behavior for saved synchronization,
segment seals, content-addressed attachments, local writer state, and
derived-index recovery. Wire requirements live in
[sync transactions v3](../contracts/sync-transactions-v3.md) and
[sync security v3](../contracts/sync-security-v3.md).

**MUST** and **MUST NOT** have their RFC 2119 and RFC 8174 meanings.

## Saved synchronization

Synchronization exchanges saved transactions, not unsaved editor actions. A
transaction affecting several pages MUST either contribute its complete result
or contribute nothing. Delivery order, duplication, and local wall-clock time
MUST NOT change the final merge-state.

Unsaved local edits remain attached to the saved versions from which editing
started. Incoming transactions and index rebuilds MUST NOT rebase or discard
those branches. Saving a branch after a concurrent update follows the ordinary
independent-field, conflict, and exact-equivalence rules.

Future-dated transactions remain visible and participate in merge. The
application reports an HLC drift warning without hiding the affected content or
excluding the remaining stream.

The protocol has no witness-based remote-stream exclusion or user-visible
witness/page flag.

## Segment and local-position behavior

A reader applies a segment only after its end seal, the exact covered length,
the seal signature over the exact covered bytes, sequence, authorization, and
causal dependencies verify. An invalid active segment does not invalidate
previously accepted sealed history and MUST NOT be repaired or deleted by a
reader.

While derived local state is retained, a device MUST NOT replace a newer
verified remote stream head with an older one. Equal sequence with a different
verified content identity (the exact-prefix content hash) is a fork and
suspends acceptance of that stream. The active→sealed transition of one logical
prefix carries identical bytes and signature — it is a role change of the file,
accepted without a fork and without re-verifying any new cryptography. A higher
sequence of the same segment is accepted only through the exact-prefix proof; a
higher sequence in a new segment is accepted through the contiguous signed
sequence range alone. A sealed partial of the cached segment below the frontier
is history (it materializes and surfaces a coverage gap), while an active file
that shrank below the cached live head is a fork.

Cached remote positions belong to the rebuildable index and store the verified
head as a content identity, never a raw file digest. Deleting that index
resets this knowledge and can expose the device to an older correctly signed
history. This is accepted reset behavior, not a claim of continuing rollback
protection.

The owner's last sequence and head belong to separate irreplaceable local writer
state. If that state is lost, the device MUST NOT continue its old stream. It
registers a new device ID and starts a new stream.

## Bootstrap and catch-up behavior

A device MUST rebuild saved state exclusively by replaying verified local
segments (the durable full history) through the deterministic materialization
path. Fresh and long-offline devices alike MUST NOT skip covered history:
checkpoints are not implemented and there is no snapshot adoption, no
fast-forward from a signed state payload, and no merge base other than ordinary
transaction history. Unsaved editing branches remain attached to their original
versions throughout.

A consistent compact merge-state cache in the derived index MAY shorten the
rebuild to an incremental catch-up: only the cached stream heads and the bytes
above the cached frontiers are verified and merged. Sealed history below a
cached head is never read on that path, and any cache inconsistency (missing,
corrupt, foreign format, schema mismatch, contradicting bytes) MUST fail closed
to the full replay above. Ordinary sync rounds apply the same cached-frontier
read filter and MUST NOT re-read sealed history below a cached head; fork and
finalization protections are unchanged.

## Attachment behavior

A transaction and its blob MAY arrive in either order. A missing but correctly
referenced blob produces a pending/unavailable attachment state and retry, not a
partial transaction or a substituted file. An object becomes available only
after its full hash and size verify.

Deleting a current reference does not authorize deletion of historical objects
in v1.

## Journal and derived-state recovery

The signed journal is the sole source of saved data. Local saves follow this
durable chain:

```text
outbox + own head → required blobs → journal → merge + index → complete
```

A crash after journal publication but before merge-state and the derived index
are updated and local outbox/recovery records are cleared leaves recovery
pending. Recovery resumes from the durable outbox and journal, reapplies
the transaction idempotently to merge-state and the derived index, and clears
local recovery records.

A fully successful save means that the journal is durable, merge-state and the
derived index are updated, and local outbox/recovery information is cleared. A
crash after journal publication but before derived-state completion MUST NOT be
described as lost user data or as an already completed save.

## Local storage recovery

Deleting or rebuilding `.noetec/cache/index.sqlite` MUST NOT destroy saved
content, unsaved editing branches, conflict resolutions, or the owner's writer
state. Content, conflicts, references, and merge results are rebuilt from signed
history (the verified full journal replay). Cached remote rollback knowledge MAY
be lost as described above.

`.noetec/state.sqlite` is not a cache. Its complete loss requires a new device
identity and a new stream. Private keys are not stored in either SQLite database.

Only `.sync` is exchanged by external file synchronization. The `.noetec`
directory is local: `.noetec/state.sqlite` holds irreplaceable writer state and
unsaved branches, while `.noetec/cache/index.sqlite` is a rebuildable cache.
Live `pages/` JSON files are neither written nor regenerated; pages are
materialized from merge state. Synchronizing the whole vault directory is
outside the supported file-sync rule.

## Acceptance scenarios

### Invalid active segment

| Step | Detail |
|---|---|
| **Given** | a device has accepted sealed history and a newer active segment |
| **When** | the active segment arrives with a mismatched covered length, hash, or signature |
| **Then** | the active segment is not applied and prior verified state remains |
| **And** | the shared source is not modified by the reader |

### Legal segment finalization

| Step | Detail |
|---|---|
| **Given** | a device has accepted an active segment at sequence 42 |
| **When** | the owner publishes the same covered content under the sealed name (no re-sign: identical bytes and signature) |
| **Then** | the sealed head is accepted as a role change without reporting a fork |

### Stale shared head

| Step | Detail |
|---|---|
| **Given** | a retained local index has verified stream sequence 120 |
| **When** | shared storage supplies a correctly signed head at sequence 80 |
| **Then** | the device does not regress or continue writing from sequence 80 |
| **And** | the inconsistency is surfaced for recovery |

### Fresh device bind

| Step | Detail |
|---|---|
| **Given** | a vault whose shared journal contains several streams and a device with no local saved state that receives the delivered `.sync` mirror |
| **When** | the device binds |
| **Then** | saved state is materialized by replaying the verified local segments in full — no history is skipped and no signed state payload is adopted |
| **And** | the rebuilt merge state and materialized pages equal the publisher's and no second welcome page or other fabricated transaction appears |

### Reference before blob

| Step | Detail |
|---|---|
| **Given** | a valid transaction references an object that has not arrived |
| **When** | the transaction is applied |
| **Then** | the attachment is shown as pending and the complete transaction remains valid |
| **When** | the correct object later arrives and verifies |
| **Then** | the attachment becomes available without rewriting history |

### Journal published before derived-state completion

| Step | Detail |
|---|---|
| **Given** | a transaction and seal are durable in `.sync`, but merge-state or the derived index has not yet incorporated the transaction and its outbox record remains |
| **When** | the application restarts after a crash |
| **Then** | recovery finishes merge-state and derived-index updates from the journal and durable outbox, then clears the local recovery/outbox record |
| **And** | the save is not reported as fully complete until recovery finishes and local recovery information is cleared |

### Rebuilt index

| Step | Detail |
|---|---|
| **Given** | a synchronized vault with conflicts, references, and unsaved editing branches |
| **When** | the derived SQLite index is deleted and rebuilt while writer state is retained |
| **Then** | content, conflicts, references, and merge results are equivalent |
| **And** | no shared history or unsaved changes are required to be rewritten |

### Lost writer state

| Step | Detail |
|---|---|
| **Given** | a device previously published its stream through sequence 42 |
| **When** | its irreplaceable local writer state is completely lost |
| **Then** | it does not continue that stream with reused sequence numbers |
| **And** | it registers a new device ID and starts a new stream |

### Future-dated transaction

| Step | Detail |
|---|---|
| **Given** | a correctly signed remote transaction exceeds the local drift warning threshold |
| **When** | synchronization applies it |
| **Then** | the content remains visible and a clock-integrity warning is reported |
| **And** | the same verified transaction set produces the same merge-state on devices with different clocks |

## Accepted residual risk

A new or reset device can receive an outdated correctly signed state if every
available shared copy has been consistently rolled back. Deleting the derived
index resets remote-head knowledge with the same limitation. The application
MUST NOT claim that signatures prove shared freshness or completeness.
