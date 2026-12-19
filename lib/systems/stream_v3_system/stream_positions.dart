// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Cached verification positions of remote streams
// (docs/contracts/sync-transactions-v3.md §10, sync-security-v3.md §8,
// STORAGE_REDESIGN_PLAN.md §8). The derived index may cache for every remote
// stream the verified head as (lastVerifiedSeq + content identity: segment
// id, first sequence, covered-byte count, exact-prefix content hash, and the
// active/sealed role the head file was read under). While that local state
// is retained:
//
// - a lower sequence MUST NOT regress local state (stale copy ignored);
// - the same sequence with a different content hash is a fork and suspends
//   the stream — the active→sealed transition of one logical prefix carries
//   IDENTICAL bytes and signature, so it is a role change, never a fork;
// - a higher sequence of the same segment is accepted only through the
//   exact-prefix proof (the previously covered bytes hash to the cached
//   content hash); a higher sequence in a new segment is accepted through
//   the contiguous signed sequence range alone;
// - already applied segments (duplicates, out-of-order redelivery) are
//   idempotent and MUST NOT replace newer state.
//
// These positions are a cache, not an independent security boundary: losing
// them (index rebuild) resets the knowledge and a device MAY then accept an
// older correctly signed history — the accepted v1 risk. The owner's own
// writer state lives elsewhere (`.noetec/state.sqlite`) and is not modeled
// here.
//
// The tracker is a pure STORE of positions and suspensions. Every
// classification decision (growth, spanning finalization, twins, stale,
// gap, fork) is made by the single VerifiedStreamReader
// (verified_stream_reader.dart) — there is deliberately no second
// classification path.

import 'package:noetec/entity/sync_tx/sync_identities.dart';

/// The cached head of one verified remote stream: the minimum needed to
/// prove growth — the last verified sequence plus the content identity of
/// the verified head prefix. Everything else (transactions, covered bytes,
/// content hash of a new candidate) is recomputed from verified bytes.
final class StreamHeadPosition {
  StreamHeadPosition({
    required this.lastVerifiedSeq,
    required this.segmentId,
    required this.firstSeq,
    required this.contentHash,
    required this.coveredBytes,
    required this.isActive,
  });

  /// Highest applied sequence of the stream.
  final int lastVerifiedSeq;

  /// Segment identity of the head (from the head file's name).
  final String segmentId;

  /// First sequence of the head segment.
  final int firstSeq;

  /// SHA-256 hex of `UTF8("noetec.segment.v3\0") || exact covered prefix
  /// bytes` of the verified head — the content identity used for every
  /// same-sequence comparison. Never a raw file digest.
  final String contentHash;

  /// Exact number of covered bytes the cached [contentHash] was computed
  /// over (the head's covered prefix length at the time it was verified).
  final int coveredBytes;

  /// The role the head file was verified under: `true` when the head is the
  /// live active file (in-place growth is provable), `false` when it is an
  /// immutable sealed file (its logical continuation is a NEW segment).
  final bool isActive;

  bool get isActiveHead => isActive;
}

/// Tracks cached verification positions and suspensions. All segments a
/// caller works with must already have passed SegmentCodec.readAndVerify;
/// accepting them against these positions is the VerifiedStreamReader's job.
class StreamPositionTracker {
  final _positions = <StreamId, StreamHeadPosition>{};
  final _suspended = <StreamId>{};

  StreamHeadPosition? positionOf(StreamId stream) => _positions[stream];

  /// An unmodifiable view of every cached position.
  Map<StreamId, StreamHeadPosition> get positions => Map.unmodifiable(_positions);

  bool isSuspended(StreamId stream) => _suspended.contains(stream);

  /// Suspends [stream] after an externally detected fork (a same-sequence
  /// content contradiction reported by the VerifiedStreamReader): no
  /// updates are accepted until the suspension is lifted.
  void suspend(StreamId stream) => _suspended.add(stream);

  /// A restorable snapshot of the suspended set.
  Set<StreamId> snapshotSuspensions() => Set.of(_suspended);

  /// Advances the cached head to [head] after the single reader verified a
  /// growth (or a legal role change): the position only ever moves to a
  /// fully verified successor.
  void advanceTo(StreamId stream, StreamHeadPosition head) => _positions[stream] = head;
}
