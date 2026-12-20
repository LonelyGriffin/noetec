# Noetec Sync Transactions v3

**Format version: 3. Status: accepted target contract; implemented for new vaults
(sync v2 is archived and not interoperable).**

This contract defines vault-wide saved transactions, state-based values,
structure, segmented streams, end seals, and transport-independent
synchronization. User keys, authorization, signature verification, and drift
warnings are defined in [sync security v3](sync-security-v3.md). Pages are
materialized from merge state; transactions reference content-addressed blobs.

**MUST**, **MUST NOT**, **SHOULD**, and **MAY** have their RFC 2119 and RFC 8174
meanings. Examples illustrate shape and do not override explicit requirements.

## 1. Scope and invariants

A saved transaction is the atomic unit of history. It MAY affect several blocks
and pages. It is not a keystroke record, global vault lock, file-path operation,
or independently signed block operation.

For the same verified transaction set and schemas, every reader MUST obtain the
same merge-state regardless of delivery order. Merge MUST be deterministic,
commutative, associative, and idempotent. Unsupported required semantics MUST NOT
be applied partially or guessed. Local wall-clock time and drift warnings MUST NOT
change this result.

These properties are guaranteed for the same ACCEPTED set: a transaction that is
deterministically rejected on the grounds of already-covered base versions (for
example a conflict resolution whose base does not cover every competing version at
the applying reader) may be part of the applied set on one device and absent on
another until delivery catches up. That is admissible: the outcome DISPLAYED after
the full set is delivered converges, and readers never diverge on the same
accepted set.

## 2. Identities and encoding

A stream ID is the canonical pair `<userId>--<deviceId>` from sync security v3.
A transaction ID is `(streamId, seq)`, where `seq` is a positive integer unique
within that stream. The first transaction has `seq = 1`; every later transaction
increments it by exactly one. It MAY be encoded as a canonical string for wire use.

A value version is globally identified by `(transactionId, changeIndex)`. A base
reference identifies one or more previous value versions. HLC is used for drift
warnings and deterministic tie-breaking, not as a substitute for base references.

Transactions are JSON objects. Unknown members MUST be preserved in stored signed
bytes and when forwarding. Readers MUST reject duplicate keys, invalid UTF-8,
unsafe numbers, malformed identities, and type-confused known members.

## 3. Transaction envelope and atomicity

The logical envelope contains:

```json
{
  "format": "noetec.transaction",
  "version": 3,
  "stream": "<userId>--<deviceId>",
  "seq": 42,
  "txId": "<canonical transaction ID>",
  "hlc": "<HLC key>",
  "parents": ["<direct causal transaction ID>"],
  "changes": []
}
```

The first transaction references no previous stream transaction. Later
transactions MUST reference their own predecessor and MAY reference direct remote
causal parents. Missing required parents leave the transaction pending; they do
not permit partial application.

`changes` contains creation, field values, structural changes, deletions, conflict
resolutions, and blob references. An empty change array is valid only for an
explicitly defined protocol marker. A transaction MUST contain at most one change
for a particular `(blockId, field)` value and at most one placement change for a
particular block.

Before application, a reader MUST validate the whole transaction, its signature
coverage, authorization, causal dependencies, and schema. All changes then apply
as one merge operation. A validation or application failure affects the whole
transaction, not an accepted subset. A drift warning does not prevent application.

Unknown optional envelope fields are retained. An unknown required change kind or
unsupported required policy makes the transaction unsupported and MUST NOT be
partially applied.

## 4. Creation and block lifecycle

A creation change establishes a globally unique block ID, its initial `type`,
placement, content, and properties. A page is created as a block of type `page`
under the virtual vault root. One transaction MAY create related parents and
children.

A repeated creation with the same ID and identical creation state is an idempotent
duplicate. Different creation state for the same global ID is an identity
conflict: readers MUST NOT silently rename either block or apply a winner. The
conflicting creations MUST be reported and left for explicit recovery. The
conflict record retains every creation state plus, per family field and version
ID, the version's base (causal metadata) — value payloads are not duplicated
into merge-state; explicit recovery reads the content from the verified
journal through these version identities. The metadata-only record is a pure
function of the transaction set: it never depends on which versions happened
to still hold values in memory when the collision was detected, so every
reader derives the identical record regardless of delivery order.

Block IDs are immutable and retired IDs MUST NOT be reused. Copying a block or
subtree assigns fresh IDs; copy-internal references target the copies.

`type` is an independently versioned value with the `conflict` policy. An explicit
one-to-one conversion preserves the block ID. Concurrent conversion to different
types produces a conflict. A conversion is valid only when its content and
property mapping is defined.

A deletion retires exactly one block and carries only the block ID, the
placement versions the deleter saw, and the delete version. Deleting a
subtree is expressed as one independent delete change per block, all inside
one transaction, so atomicity comes from the transaction rather than from a
shared change payload. Page deletion follows the same per-block rule.
Concurrent additions to a deleted subtree are never silently retired: a
concurrent edit, move, or new child inside the subtree produces a conflict
rather than silent deletion of the concurrent work.

A block's tombstone records EVERY competing delete version of that block
(sorted; the smallest by the numeric version order is the primary) plus the
union of the deleter bases. Overlapping concurrent deletes merge by this
pure union, never by delivery order, so a delete delivered after a keep-alive
resolution is never lost and no reader converges on a different outcome. An
explicit structural resolution that keeps the block alive MUST cover every
competing delete version it overrides; while some competing deletes are
acknowledged by a resolution and others are not, the retirement stays
contested and derived as a conflict. Tombstones and their bases are retained
permanently in version 1.

## 5. State-based field values

Block data is divided into `content`, `type`, individual `props.<key>` values, and
structure. A field change contains:

```json
{
  "kind": "field",
  "blockId": "<global block ID>",
  "field": "props.status",
  "base": ["<previous value version>"],
  "version": "<transactionId/changeIndex>",
  "value": "doing",
  "policy": "conflict"
}
```

`value` is the complete new state of that field, not a textual patch. Unchanged
fields MUST NOT receive a new version. The writer determines changed fields by
comparison with its editor/save base.

For each value, a reader distinguishes:

1. **Fast-forward:** every current competing version is identified as covered by
   the incoming base; the incoming value replaces them.
2. **Already covered:** the incoming version is already present or covered by the
   current value history; it is ignored idempotently.
3. **Concurrent:** neither value history covers the other; the field policy is
   applied.

HLC ordering alone MUST NOT classify a value as causally newer. A missing or
unknown base MUST NOT be treated as fast-forward.

Field versions, unresolved alternatives, and equivalence relationships are part
of merge-state. Once a deterministic resolution is recorded, it MUST be identical
on every reader.

Merge-state retention is compact; the verified journal is the only full
history. Current heads carry their values — they are what reads, materialized
pages and read views, search, conflict display, and new saves consume. A
covered (non-head) version retains only the causal metadata: its version ID, its
base, and its merge policy; its value payload is never stored in merge-state (the canonical
snapshot marks such a record `evicted`, never with a stand-in value), and no
classification rule — fast-forward, stale, concurrent, LWW, equivalence,
explicit resolution, idempotent re-delivery — ever reads it back. Placement
versions keep their tiny structural payloads (`parent`/`order`) because the
structural display fallbacks read covered versions. The causal metadata DAG
still grows with history; the compaction bounds value payloads and full
transactions, not causality. An applied transaction is recorded in merge-state
as a compact summary (stream, sequence, HLC key, causal parents, change count,
and a content hash for same-ID-different-content fork detection), never with
its changes.

### 5.1. Explicit resolution and equivalent versions

A content conflict is resolved only by an explicit user resolution saved as an
ordinary transaction. The resolution base MUST identify every version that the
user resolved. No automatic three-way merge is part of the saved merge protocol.
A visual comparison tool MAY help the user produce the resolution.

When a resolution and another concurrent version have exactly equal values under
the shared canonical domain comparison, they are equivalent. Readers MUST retain
that equivalence so a later edit based on either equivalent version is classified
identically. Equivalence does not rewrite the resolution or its base and MUST NOT
be inferred from similarity.

When the values differ, the resolution and the concurrent version form a new
conflict. It is again resolved only by an explicit user operation.

## 6. Content, properties, and schemas

`content` is one complete rich-text value using the shared block/inline schema.
Concurrent content values are retained with their common base for visual
resolution. LWW MUST NOT discard a concurrent user content edit.

Each built-in property schema declares one policy:

- `conflict` preserves concurrent values for resolution;
- `LWW` selects by the total order of version HLC, stream ID, transaction ID, and
  change index;
- a named specialized policy defines its complete deterministic semantics.

A transaction's declared policy MUST match the identified schema. Schemas and
their versions MUST be available to every applying reader. Conflicting or unknown
required schema declarations make the change unsupported rather than granting a
writer freedom to choose a different merge rule. User-defined properties without
a specialized schema use `conflict`.

The initial version of a property, type, or content value has an empty base.
Clearing a value is different from deleting its property or block.

## 7. Structure and ordering

Placement is versioned independently of content and scalar properties:

```json
{
  "kind": "placement",
  "blockId": "<global block ID>",
  "parent": "<new parent block ID>",
  "orderKey": "<opaque fractional order string>",
  "base": ["<previous placement version>"],
  "version": "<transactionId/changeIndex>"
}
```

A block has at most one applied structural parent. Reference/query occurrences do
not create placements. Independent placements MAY merge automatically only when
their result is unambiguous.

Concurrent placements of the same block, delete/modify, delete/move, and any result
that would create a cycle MUST be represented as a structural conflict unless the
defined schema has a uniquely determined automatic result. A reader MUST NOT pick
a winner by arrival order or local device identity. Where a unique common base
exists, its unambiguous placement remains the displayed base state while the
conflicting candidates are retained. A structural conflict is resolved by an
explicit transaction whose base covers all resolved versions.

Order keys are non-empty UTF-8 strings from a restricted schema, compared by their
defined canonical byte order and then by transaction ID. IEEE floats MUST NOT be
used. Equal keys on different blocks are ordered deterministically and are not by
themselves a conflict. Rebalancing order keys requires an explicit transaction
and MUST NOT be a reader-local normalization.

## 8. Segmented stream storage

A stream directory is:

```text
.sync/streams/<userId>--<deviceId>/
```

It contains at most one current active segment and any number of immutable sealed
segments. `state.json` is a mutable discovery hint and is not proof.

A segment is UTF-8 JSONL with LF endings. Each transaction occupies one JSON
object line. The final line is exactly one minimal seal object (§9) serialized
with the shared canonical JSON codec. Blank lines and trailing records after
the seal are invalid. The same logical prefix MUST serialize to the same stored
bytes.

Each sealed segment is immutable. Segmentation and file naming do not change
logical transaction IDs or sequence. Sequence ranges MUST be contiguous within
and between segments. Order between segments is established by the stream
identity plus the contiguous signed sequence ranges alone; there is no hash
chain between segment files, and readers MUST NOT maintain one. Cold repacking
that changes sealed bytes is outside version 1 and requires a separate
protocol; readers MUST NOT silently rewrite existing segments.

## 9. End seals

The seal is a minimal terminal record and nothing else:

```json
{"kind":"seal","format":"noetec.segment-seal","version":3,"signature":"<Ed25519 signature>"}
```

The signature is computed over the exact covered prefix bytes:

```text
signingInput = UTF8("noetec.segment.v3\0") || exact transaction prefix bytes
```

where the prefix is every transaction line including its LF terminator.
`coveredBytes` (the exact byte count before the seal record) and `contentHash`
(`SHA-256` of the same signing input bytes) are computed from the verified
file, not stored in the seal. The seal deliberately does NOT restate the
stream, segment, sequence range, or a `final` flag: those are carried by the
verified transactions, the file name (`<segmentId>.active.jsonl` or
`<segmentId>.sealed.jsonl`), and the reader's context. Any change to any
covered byte — including a different Unicode normalization form of user
content — changes the signing input and invalidates the signature. The signing
input is never a re-serialization of the seal object and never uses Unicode
normalization.

An active file holds exactly one end seal. Adding a transaction logically
replaces the old seal with the new transaction line and a fresh seal. The file
still contains exactly one end seal. The new seal covers all transactions in
the active segment.

A sealed segment MUST NOT change. Closing (active→sealed finalization) is a
publication step only: the sealed file carries THE SAME bytes and the SAME
signature as the active file for one logical prefix — no re-signing, no new
cryptographic operation, and never a fork. Active→sealed is a role of the file
name, not a flag inside the seal. An empty segment SHOULD NOT be published.

### 9.1. Writes and recovery

A single suffix write MUST NOT be assumed atomic. The owner durably stores enough
outbox information to reconstruct the active segment before changing shared
state. If an old/new guarantee is required, the writer uses temp-file publication
and atomic rename on the same filesystem.

After a partial write, the owner reconstructs the exact transaction bytes,
rehashes, reseals, and republishes its active segment. A reader MUST NOT repair,
truncate, or delete the source.

### 9.2. Read validation

A reader verifies the seal shape, the exact covered length, the seal signature
over the exact covered prefix bytes, stream identity, and the sequence range.
A sealed segment with an invalid seal is rejected. An invalid active segment is
not applied; previously verified local state and sealed segments are retained.

Readers MAY cache verification by exact source digest. They MUST NOT apply an
unsigned suffix or skip a malformed transaction and continue with dependent
records.

Stream-level classification — active growth, sealed spanning finalization,
rotation twins, stale deliveries, gaps, and forks — is ONE algorithm
(VerifiedStreamReader) shared by incremental synchronization, state rebuild,
and full materialization; the segment codec is only a strict parser plus
signature verifier and never a second classifier.

## 10. Local positions and ordinary sync

The derived index MAY store for every remote stream the verified head as a
content identity:

```text
lastVerifiedSeq, segmentId, firstSeq, contentHash, coveredBytes, isActive
```

where `contentHash` is the SHA-256 of the domain-separated exact covered
prefix of the verified head. These are cache entries and optimization hints,
not independent trusted state. A raw file digest is NEVER a signing input or
a stream-head identity; it MAY be used only as a transport/revision digest
(watcher bookkeeping, verification caches, the `state.json` hint).

While local derived state is retained:

- a lower sequence MUST NOT regress local state;
- the same sequence with a different content hash is a fork and suspends that
  stream — the active→sealed transition of one logical prefix carries
  identical bytes and signature, so it is a role change, never a fork;
- a higher sequence of the same segment is accepted only through the
  exact-prefix proof: identical segment id and first sequence, and the
  previously covered bytes hash to the cached content identity;
- a higher sequence in a new segment is accepted through the contiguous
  signed sequence range alone;
- already applied transaction IDs are idempotent and MUST NOT replace newer state.

Loss of the derived index is a reset of this cached knowledge. A reset device MAY
accept an older correctly signed shared history, as the security contract permits.

The owner's last sequence and head are different: they are irreplaceable local
writer state and MUST NOT be stored only in the rebuildable index. The durable
own head records its content identity (never a raw file digest). If that writer
state is lost, the device MUST NOT continue the old stream; it obtains a new
`deviceId` and starts a new stream from sequence 1.

Ordinary synchronization exchanges stream heads, transfers missing valid segments,
and incrementally merges their transactions. Any future server or P2P transport
MUST use the same logical transactions and seals even if its framing differs; such
transports are not current implementation coverage. There are no
`seen` fields, witness evaluations, or remote-stream exclusions.

An ordinary sync round MUST NOT re-read sealed history that cannot change the
merge outcome: with a cached position for a stream, only the cached head's
segment (under any file role) and the segments after it are fetched and
verified; sealed files below the cached head segment are skipped without
verification, and a stream without a cached position is read in full. This is
ONE cached-frontier read filter shared by the warm-restart catch-up (§11) and
the ordinary round — the single stream reader still classifies every fetched
segment, and fork, gap, and finalization protections are unchanged. When a
peer's listing contains nothing at or above the cached frontier, the reader
falls back to the full listing so the delivery is classified honestly
(stale/gap) instead of being silently skipped.

## 11. Bootstrap and catch-up (cold full replay, warm compact cache + verified tail)

The COLD bootstrap and catch-up path verifies every segment file of the locally
mirrored `.sync` area and replays the full accepted history through the
deterministic materialization rules (§1, §10). Fresh devices, devices whose
derived index was deleted or discarded, and devices whose cached state cannot be
proven consistent all use this path; it must always be able to rebuild the full
state. Unsaved editing branches remain attached to their original versions
throughout.

A WARM restart does not replay covered history. The rebuildable derived index
(ADR-0015) caches the compact merge-state — current head values with provenance,
placements, creation/identity state, tombstones, identity conflicts, schemas,
and the verified stream frontiers. Historical version metadata and transaction
summaries are NOT cached: the signed journal supplies them on demand. On bind,
the device restores the cached state only when it was merged under the same
schema set and covers every cached verification position (and the durable own
head) contiguously; it then verifies through the same single stream reader only
the cached head segments (including a legal active→sealed finalization) and the
bytes above the cached frontiers, merging the new suffixes incrementally. Sealed
segments below a cached head are never read. Any missing, corrupt,
foreign-format, schema-mismatched, or inconsistent cache — including a delivery
that tops out below a cached frontier or contradicts it — fails closed to the
cold full replay, which reports coverage gaps exactly as before. The cache
memoizes a deterministic function and is never a second authority: deleting it
is always safe and never touches writer state or unsaved branches.

Incremental synchronization (§10) then advances the verified frontier
transaction by transaction: ordinary sync rounds fetch, verify, and merge only
the history newer than the cached positions, so a warm device does not replay
the covered past even though a cold device must be able to rebuild it in full.

Between rebuilds the derived index updates INCREMENTALLY: an applied
transaction set (a local save or a round's merged suffix) rewrites only the
affected blocks' rows — including the displayed subtree of a structural
change — and upserts the corresponding normalized merge-state cache rows
(one hash-verified row per current block plus schema/frontier meta rows) in
ONE SQL transaction, optionally together with the cached stream positions.
Historical summaries are not cached: causal predecessors are loaded from the
journal on demand. A failure rolls back the whole operation; the derived
tables, the state cache, and the positions always move together. Full-table
rebuilds remain for bind, recovery, and gap heal, and the whole index stays
fully rebuildable from the journal.

## 12. Journal publication, derived state, and completion

The signed journal transaction is the atomic authority and sole source of saved
data. Pages are materialized from merge state for reads; saving never depends on
writing or recovering separate page files. Writers MUST durably record the
outbox entry (the transaction and affected set) and own head before publishing
to shared state. The durable save chain is:

```text
outbox + own head → required blobs → journal → merge + index → complete
```

The order is:

1. durably record the transaction and affected set in the outbox and update the
   own head in local writer state (`.noetec/state.sqlite`);
2. publish required content-addressed blobs;
3. append the transaction and seal to the `.sync` stream;
4. apply it idempotently to merge-state and update the derived index
   (`.noetec/cache/index.sqlite`);
5. clear the outbox entry and other local recovery records and mark publication
   complete.

After step 3 the signed history is durable, but a crash can still leave
merge-state or the derived index behind the journal. Recovery resumes from the
durable outbox and journal and completes steps 4–5 idempotently. A save is
reported as fully completed to the user only after merge-state and the derived
index are updated and local recovery/outbox records are cleared. An intermediate
failure after journal publication is reported as recovery pending, not as loss
or as an ordinary successful save.

A file-sync observer of `.sync` MUST use verified signed segments and
transactions, not file observation order, to determine transaction atomicity.

## 13. Retention and compatibility

Version 1 of this architecture retains the complete transaction history and all
tombstones. Nothing authorizes history deletion. Retention epochs, GC,
rebootstrap horizons, and partial replication require a separate contract.

Sync v3 is a new wire format with no migration from or wire compatibility with
sync v2. Existing v2 history is not translated or continued. Older vaults,
sessions, and local writer-state schemas are not migrated, and checkpoints are
not part of version 1 of this architecture. Readers MUST NOT
accept per-page sync v2 entries, entry-level signatures, or witness fields, and
the formats MUST NOT be mixed in one stream.

## 14. Conformance evidence

Tests MUST include:

- independent field edits, fast-forward, stale, and concurrent values;
- explicit content resolution, exact-value equivalence, and descendants based on
  equivalent versions;
- repeated conflicts after a resolution with a different concurrent value;
- merge commutativity, associativity, idempotence, and convergence;
- creation, conversion, copy, per-block subtree deletion, and global identity
  collisions;
- structural conflicts, order-key ties, cycles, and delete/modify/move;
- exact-byte seal vectors: any change to any covered byte, including a Unicode
  normalization change of user content, invalidates the signature; the seal is
  deterministic;
- legal active-to-sealed transition with IDENTICAL bytes and signature — no
  re-sign, never a fork;
- deterministic reseal and canonical stored seal bytes;
- growth, sealed spanning finalization, rotation twins, stale heads, missing
  middle segments, and same-sequence forks classified identically by the single
  reader through incremental sync and full materialization;
- partial active writes, torn delivery, and crash recovery reproducing the exact
  published bytes from the durable outbox;
- cold bootstrap and catch-up by full replay of the verified local journal, with
  incremental sync rounds advancing the cached frontier;
- crash recovery between journal publication and derived-state completion,
  finishing merge/index updates and outbox/recovery cleanup from the durable
  outbox and journal without losing or duplicating the transaction;
- real file-based envelope transfer. Future server/P2P transports require their own
  conformance evidence before implementation coverage is claimed.
