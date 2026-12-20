# Storage Measurements and Tuning (Simplified Architecture)

> **Status:** completed 2026-12-15 on Windows 11 Home (Build 26300), in debug
> mode with `flutter test` (JIT; release/AOT was not measured). All numbers
> below are actual outputs from the profiling harness on the real production
> pipeline (Stage7Device / WriterStateStore / segments / seals / merge / warm
> cache / Ed25519 / real filesystem), not estimates. Platform: Windows.
>
> Configuration: **final simplified architecture** — no checkpoints
> (bootstrap/catch-up uses only replay of verified segments; the warm path uses
> a compact merge-state cache), minimal exact-byte seals without NFC and without
> a `previousSegmentHash` chain, independent tombstones, compact merge state
> (values only at heads), a warm cache in the rebuildable index, a single
> `VerifiedStreamReader`, and a normal sync round with a cached-frontier filter
> (sealed history below the cached head is not read). There is one storage
> tuning threshold: active→sealed rotation at 1 MiB of covered bytes.
>
> **Journal-only note (2026-12-20):** the measurements below from 2026-12-14/15
> predate live-page removal. A fresh journal-only `VaultWriter` measurement is
> recorded separately below. The historical `JSON projections` row is retained
> only as historical context; the current model writes no `pages/` files and saves
> via `outbox + own head → blobs → journal → merge + index → complete`.

## How to reproduce

Profiling harness (intentionally located outside `test/` so that a normal
`flutter test` does not run it; the temporary directory is deleted in tearDown):

```bash
flutter test tool/profile/storage_history_profile_test.dart
```

Scenario: 1200 consecutive saves of one paragraph (~850 bytes per transaction),
one stream, one vault; measuring save cost, `.sync` sizes, merge-state structural
compactness, cold bootstrap of a NEW device against the delivered journal, warm
restart with read counts, one normal sync round, and a watcher scan. Both
startup measurements stop only after the first sync chain completes AND both
the live merge state and persisted cache match the reference — these are
identical boundaries that include post-merge index work. Therefore, the old cold
measurement stopping point based on a single state fingerprint is no longer
used. Invariants asserted inside the profile: the new device's fingerprint
matches the publisher byte for byte; warm restart and full replay reproduce the
live state exactly; sealed files below the cached head are not read on any path;
non-head values and full changes are absent from merge state.

Regression tests for delivery/rotation/bind/gap/frontier behavior:

```bash
flutter test test/lib/systems/sync_v3_system/stage8_delivery_and_tuning_test.dart
flutter test test/lib/systems/sync_v3_system/stage5_warm_restart_test.dart
flutter test test/lib/systems/sync_v3_system/sync_pipeline_test.dart
flutter test test/lib/systems/stream_v3_system/verified_stream_reader_test.dart
```

## Baseline of the previous model (measured 2026-12-14, configuration with checkpoints)

One active segment file grew indefinitely, and every save rebuilt and signed
the entire file; bootstrap relied on checkpoint infrastructure (now removed).
The numbers are retained as a historical reference point; comparison with the
current configuration below is cautious (the save path has a different code
base).

| Metric | Value (previous model) |
|---|---|
| save at tx 10 / 400 / 1200 | 31 ms / 96 ms / **210 ms** |
| Total time to build 1200 saves | **151.7 s** (quadratic growth) |
| `.sync` after history | 2 files, 1,045,925 bytes (active ~1 MiB) |
| cold open (bind) | 480 ms |
| warm open | 533 ms |
| isolated full replay (1202 tx) | 307 ms |
| watcher scan (2 files) | 19 ms |

## Earlier actual numbers (measured 2026-12-15, after eliminating full rebuild on cache hit)

| Metric | Value (configuration at that time) |
|---|---|
| save at tx 10 / 200 / 400 / 800 / 1200 (active segment grows to ~1 MiB) | 29.7 / 74.6 / 134.2 / 207.7 / **220.3 ms** |
| **save with a small segment (24 KiB rotation threshold), tx 10 / 100 / 200 / 400** | **24.7 / 26.3 / 41.0 / 27.3 ms** — no O(history) growth from the index/cache |
| Total time to build 1200 saves | **182.1 s** (debug JIT) |
| One save after warm restart (tx 1201) | 376.5 ms |
| `.sync` after history | **4 files, 1,046,973 bytes** (1,045,268-byte active segment, `state.json`, `users.json`, `devices/<userId>.json`) |
| Page JSON projections (historical 2026-12-15 run; removed in journal-only) | 1 file, 446 bytes (no live page projection files exist today) |
| **Cold bootstrap of a NEW device** (fully completed bind + its first sync chain + persisted cache) | **927 ms**: 1 segment file (1,045,428 bytes) fetched+verified, **1201 tx** merged, fingerprint and cache matched the publisher |
| **Warm restart** (cache hit, same completion boundaries) | **476 ms**, local segment reads: **2 files** (active head on bind and on the first round); sealed history below the head was not read; no full cache rebuild on a hit |
| **Normal sync round** (warm, nothing new) | **18 ms**, 0 segment files fetched; while the head is actively growing, only the head file is read |
| **Verified full replay** (verify + merge = the real cold path) | **706 ms** for 1202 transactions (linear) |
| Watcher scan (2 files) | cold 16 ms → warm 17 ms |
| Coverage gaps after building history | 0 |

### Journal-only measurement (2026-12-20)

The same profiling harness passed after live-page removal. These are debug JIT
numbers on the same Windows host; they are a control measurement, not a benchmark
with statistically significant repetition.

| Metric | Journal-only result |
|---|---|
| Save at tx 10 / 200 / 400 / 800 / 1200, 1 MiB active segment | 20.0 / 61.1 / 99.1 / 183.6 / **223.8 ms** |
| Save with 24 KiB rotation, tx 10 / 100 / 200 / 400 | 17.8 / 18.6 / 18.8 / **19.3 ms** |
| Total time to build 1200 saves | **168.0 s** |
| One save after warm restart (tx 1201) | 362.7 ms |
| `.sync` after history | 4 files, 1,046,973 bytes |
| Live `pages/` files | **0** |
| Cold bootstrap of a new device | **918 ms**, 1 segment / 1,045,428 bytes, 1201 transactions |
| Warm restart | **492 ms**, two reads of the active head; no sealed history reads |
| Ordinary sync round without new data | **21 ms**, 0 fetched segments |
| Verified full replay | **708 ms**, 1202 transactions |
| Watcher scan | cold 19 ms → warm 17 ms |
| Coverage gaps | 0 |

### Mechanism: why save no longer grows with history

The previous hot path performed three O(history) operations on every save:
`MergeStateCodec.encode(state)` for the entire state, `DELETE`+`INSERT` of all
derived tables (including all transaction summaries), and a complete
`canonicalSnapshot()` for the schemas. Now:

- **Normalized warm cache**: instead of one JSON document, there are
  `merge_state_meta` tables (schemas and verified stream frontiers) and
  `merge_state_blocks` (one hash-verified row per current block: tagged head
  values, creation, tombstone deleteVersions, equivalence). Historical versions
  and transaction summaries are NOT stored in the cache: the journal is read
  selectively only when necessary. Save rewrites only rows for affected blocks.
- **Incremental apply** (`IndexApplyTransactionsCommand`, shared by local save
  and remote rounds): the worker derives rows only for affected blocks from the
  post-merge state (structural changes expand to the displayed subtree —
  page/parent propagation), rebuilds the entire conflicts table for structural
  changes (cycles/placement are global), and updates only field-conflict rows
  for affected blocks for content-only changes. Historical summaries are not
  persisted.
- **Atomicity**: derived rows + cache rows + stream positions are committed in
  ONE SQL transaction; an error rolls back everything. Positions cannot become
  newer than the state. Writer state is untouched, and the cache is fully
  rebuildable.
- **Full rebuild remains** for cold/bind/recovery/gap-heal and reset.
- **In-memory derived indexes** (not a second source of truth, rebuilt from the
  same data in one call): per-stream head (the maximum applied seq — an O(1)
  continuity check instead of scanning the entire history on every apply;
  maintained by engine apply and codec restore) and a placement-edge index cache
  for structural derivation with targeted invalidation through the placement
  family's mutation stamp (content-only apply does not invalidate it;
  placement/identity/delete/new block invalidate it exactly on the next derive).
  The rebuild counter is checked by a structural test, not by timing.
- Regressions: `test/lib/systems/index_system/index_incremental_test.dart`
  (incremental == full for snapshots/queries; byte identity of old rows;
  rollback of a failed apply), the `merge_state_compaction_test.dart` groups
  "stream head index and placement edge cache" and "deep ancestry walks", and
  structural per-row proof — stored rows, not timings.

### Merge-state structural compactness (asserted by the profile)

- 2 blocks, **6 head value records** — values are stored only at heads;
- **1200 covered-version metadata records** — covered versions in live merge
  state store identity/base/policy (the metadata DAG grows with history,
  O(history));
- **1201 transaction summaries** in live merge state — full changes are not
  persisted. Neither is historically duplicated in the warm cache: only current
  blocks and verified stream frontiers remain;
- non-head values and full changes are absent by construction (asserted in the
  profile).

## Reading the numbers

- **The remaining save cost is the active segment, not history.** With a fixed
  small segment (24 KiB rotation threshold), save stays within 24.7→27.3 ms
  across all 400 saves. The growth from 29.7 to 220.3 ms in the main scenario
  is linear re-signing of the growing prefix (up to ~1 MiB); the 1 MiB rotation
  threshold bounds it with one jump per segment. In the 1200-save scenario,
  rotation had not yet occurred (1,045,268 < 1,048,576 bytes), so total history
  build time is quadratic within a segment and linear between segments. This is
  the measured rationale for rotation; history (`merge_state`, summaries,
  derived tables) no longer contributes to save cost.
- A direct "after" comparison with the baseline is invalid: the save path
  changed (incremental cache/index, O(1) stream lookup, cached placement index,
  minimal seal, checkpoint infrastructure removed). Absolute debug-JIT numbers
  are higher than release/AOT would produce on the same machine; no speedup is
  claimed.
- Honest O(history) remains only where it is genuinely necessary: the live
  merge-state metadata DAG and cold replay are linear in history. Warm restore
  reads only current blocks and stream frontiers; historical versions and
  summaries are read selectively from the journal on demand.
- Cold bootstrap of a new device is a complete fetch+verify+merge of the
  delivered journal through the normal pipeline: sub-second for 1 MiB of
  history. Warm restart does not read sealed history below the cached head at
  all (1 file = the active head). A normal round with no changes takes tens of
  milliseconds and fetches zero files when the head is unchanged (when it grows,
  only the head file is read — the `sync_pipeline_test.dart` regression).

### Fresh-device bootstrap (bind → ready → first round)

A fresh device materializes an empty local mirror on bind (the cold path), and
its first sync round catches up through the normal pipeline: fetch, verify,
merge 1201 transactions, fingerprint matches the publisher byte for byte, the
new device's `ownHead` remains 0 (its own history is not rewritten), and no
duplicate welcome is created. The profile measures this end to end (927 ms,
including sync-chain completion and cache persistence).

### Why warm and cold used to take similar time

The previous warm-path implementation read and verified the cache's entire
causal history, defeating the purpose of fast restoration. Now the cache stores
only current state and stream frontiers: warm (476 ms) is faster than cold
(927 ms) in the same full measurement, including sync-chain completion and
cache persistence. History still remains in the journal and is loaded
selectively when needed rather than on every startup.

## Selected thresholds and rationale

| Threshold | Value | Rationale |
|---|---|---|
| Active→sealed rotation | 1 MiB of covered bytes | A full rewrite of ~220 ms in the latest measurement (debug JIT) occurs infrequently; the segment remains small for delivery and diffing. This is a local performance policy, not a security contract (plan §8). |

Cold packing is NOT implemented: there is no measured evidence that it is needed
(files are text, segments are ≤ 1 MiB, and replay is linear and sub-second).

## Correctness fixes (confirmed by regression tests)

1. **Coverage gap during partial delivery**: `materialize` with a cached
   position and missing middle segments detects the gap (contiguous floor <
   cached position, including the local stream against durable head); the last
   complete page state and the index are preserved; `historyCoverageGap` is set
   (explicit recovery pending); catch-up performs an idempotent re-materialize
   in the round. Fork/gap protection is not weakened; deleting the index is not
   used as a "solution".
2. **Watcher did not see blobs**: the scanner traverses `.sync/blobs/sha256/**`
   (identity = name, without reading bytes; the pipeline verifies contents
   before publication). Late blob delivery wakes a round and clears the waiting
   state (regression test).
3. **Sealed segment overlapping the cached active tail**: the same prefix proof
   as active growth accepts "finalization+continuation" in one file (otherwise
   it is a fork/gap as before).
4. **Save in a gap is prohibited** (per review): `publishSave` is rejected with
   StateError BEFORE `beginPublication` — neither seq, outbox, nor the WAL
   branch changes, and merge state and the index are not overwritten; recovery
   of already written outbox entries is not broken; the same save works after
   healing (regression test).
5. **Sealed/active twin after rotation** (per review): a batch containing a
   sealed file and its leftover active copy (identical bytes and signature —
   the filename determines the role) is deduplicated to the sealed copy; a lone
   twin against the cached sealed head is stale, not a gap or fork; DIFFERENT
   contents in the same range remain a §10 fork (regressions in
   `verified_stream_reader_test`).
6. **Watcher cache only for immutable files** (per review): digest reuse based
   on (mtime,size) is limited to sealed segments and CAS blobs; mutable active
   files and `state.json` are always reread — a same-stamp rewrite of a mutable
   file cannot be silently absorbed. The cache benefit for immutable files is
   preserved.
7. **Rounds and warm restart do not read sealed history below the frontier**
   (stage 6): one cached-frontier filter (`filterSegmentsAtOrAboveFrontier`) is
   shared by warm bind and normal rounds; the head (of either role) and
   everything newer are checked, and streams without a cached position are read
   in full; fork/finalization decisions are still made by the single
   `VerifiedStreamReader` (`sync_pipeline_test.dart` regression, with reads
   counted by the profile).
8. **Ancestry traversals are iterative** (stage 6): `isAncestorVersion` /
   `isAncestorTransaction` are non-recursive — deep history (a profiling test
   with a 100k chain) does not overflow the stack; a visited-node guard ends
   traversal when corrupted metadata contains a cycle.

## Unverified

- **Android/SAF**: not verified — no running emulator or connected device was
  available in the environment. No claims are made.
- **Real Dropbox**: not used; the partial/stale/out-of-order delivery model was
  reproduced by local manipulation of vault roots.
- Profiling numbers are debug JIT (`flutter test`) on Windows; release/AOT
  numbers were not measured and may differ severalfold.
- RSS memory and speedups of individual stages are not claimed: the profile
  records time, file/byte counts, and read counters, not memory.
