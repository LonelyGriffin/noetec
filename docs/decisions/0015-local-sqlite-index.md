# 0015: Local Writer State and Rebuildable SQLite Index

## Context

Global blocks, backlinks, full-text search, query views, calendars, and long
histories need indexed access. Rebuilding these views from JSON and JSONL on every
read would be expensive. A native local index is acceptable, but a SQLite database
inside `.sync` would be copied independently of its SQL transaction boundaries.

Not all local information is a cache. Derived search data can be rebuilt, but the
owner's last stream sequence and unfinished publication state cannot always be
recovered from shared storage after a rollback or missing tail. Mixing those
categories makes an allegedly disposable database irreplaceable.

## Decision

Use two separate local SQLite databases under `.noetec`, outside `.sync` and never
synchronized.

### Local writer state

`.noetec/state.sqlite` stores irreplaceable device-local state:

- the local device ID;
- the owner's last stream sequence and head;
- the current active-segment identity;
- the durable publication outbox and crash-recovery information;
- unsaved edit logs and their original value-version bases.

It is not a cache and is not rebuilt from shared history. Saving a transaction and
advancing its local writer state use one local atomic operation. Loss of this
database means the device cannot safely continue its previous stream: it obtains
a new device ID and starts a new stream. Private keys remain in operating-system
secure storage, not in this database.

### Derived index

`.noetec/cache/index.sqlite` stores pages, blocks, properties, references,
conflicts, blob availability, FTS, view data, cached remote verification
positions, and the compact merge-state warm-restart cache. It is fully
rebuildable from signed history (the full verified journal replay). The
normalized `merge_state_*` tables (one row per current block plus meta rows,
each independently hash-verified) cache the compact merge-state itself — current
head values with provenance, placements, creation/identity state, tombstones,
identity conflicts, and the verified stream frontiers — so a warm restart verifies
only the cached stream heads and the bytes above the cached frontiers instead
of replaying the whole history. Historical version metadata and transaction
summaries are NOT cached: the signed journal supplies them on demand. A validated
cache hit keeps its normalized rows and applies only the caught-up tail
incrementally; a full rebuild is reserved for cold starts, recovery, gap healing,
and resets. Full transactions and non-head values are never cached; the cache is
an optimization, not an authority: any
missing/corrupt/foreign-format row, merge-schema mismatch, or inconsistency
with the verified bytes or the cached positions sends the bind down the safe
full-replay path.

Deleting this index loses optimization and cached rollback knowledge. The reset
device may accept an older correctly signed shared history, which is an explicit
limitation of the chosen trust model. No irreplaceable user or writer data may be
stored only here.

Run expensive work outside the UI isolate. Both schemas are versioned, but only
the derived index may be discarded because of a schema or integrity failure.
Schema migrations and backward compatibility are not supported in the current
pre-alpha: only writer-state `schemaVersion` 4 opens, and any other version is
rejected without modifying the file and follows the explicit new-device
recovery flow.

### Writer-state schema (`PRAGMA user_version`)

- `meta(key, value)`: `device_id`, `user_id`, `created_at_ms`.
- `own_stream(id = 1, last_seq, active_segment_id, active_first_seq,
  active_content_hash, active_covered_bytes)`: durable own stream head.
- `outbox(seq, tx_bytes, affected_set, stage, updated_at_ms, required_blobs)`:
  exact transaction bytes, sorted affected block IDs, the recovery stage
  (`recorded` / `journalPublished` / `mergeApplied`), and a JSON array of
  `{reference, sourcePath}` entries for required CAS objects. `sourcePath` is a
  native local path, never a canonical sync path. `required_blobs` is mandatory
  (`TEXT NOT NULL`) and is `[]` when the transaction requires no blobs; a
  missing (`NULL`) or malformed value is corrupt writer state
  (`WriterStateUnusableException`).
- `active_entries(seq, tx_bytes, affected_set)`: exact bytes of the current
  active segment for deterministic resealing until rotation.
- `branches(branch_id, updated_at_ms)` with `branch_base`, `branch_current`,
  `branch_created`, `branch_deletes`: durable unsaved-branch WAL.

Only `PRAGMA user_version = 4` with the exact v4 table layout opens. Any other
version — older or newer — is rejected as `WriterStateUnusableException` without
changing `user_version` or any stored rows; `VaultWriter` routes that failure to
the explicit recovery flow (a new device ID and a new stream). Local schema
changes never alter sync v3 wire formats.

The concrete schemas are implementation concerns rather than wire contracts.
Target responsibilities and rollout are recorded in
[the storage redesign plan](../../STORAGE_REDESIGN_PLAN.md).

## Status

Accepted and implemented (writer state, derived index, and the warm-restart
merge-state cache).

## Consequences

- Derived data can be deleted without destroying unsaved work or causing reuse of
  old own-stream sequence numbers.
- Save publication and writer-head advancement share a local transaction boundary.
- Queries, backlinks, search, and incremental verification need not scan the full
  journal on every read.
- Cache loss remains non-destructive to irreplaceable data but may reset accepted
  rollback protection.
- Writer-state loss has an explicit recovery outcome: a new device identity.
- Native SQLite/FFI is an allowed platform dependency; heavy calls must not block
  Flutter's UI isolate.
- A shared SQLite file remains unsuitable because file sync does not reproduce
  SQLite ACID boundaries or reliably deliver its WAL/journal companions.

## Alternatives considered

- **One SQLite database for everything** — makes the whole database non-disposable
  or risks losing writer state when the cache is cleared.
- **A small writer-state file** — viable, but separate atomic updates are harder
  to coordinate with the outbox and unsaved logs than one local SQL transaction.
- **Trusted remote cursors in writer state** — would preserve rollback detection
  after index deletion but is intentionally excluded from the simpler trust model.
- **Full JSONL scan for every query** — simple but does not scale with history and
  global block views.
- **Shared per-device SQLite databases** — reduce file count but remain vulnerable
  to torn, stale, or incomplete binary copies and cannot be merged by file sync.
- **A pure-Dart custom index** — avoids native dependencies but requires building
  storage and full-text infrastructure already provided by SQLite.
