// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The SINGLE stream reader of sync v3 (docs/contracts/sync-transactions-v3.md
// §9–§11, STORAGE_REDESIGN_PLAN.md §8): one classification algorithm over
// already cryptographically verified segments, shared by incremental sync
// (SyncPipeline), state rebuild (SyncStateRebuilder), and the bind-time full
// materialization. There is exactly one set of rules for active growth,
// sealed spanning finalization, rotation twins, stale deliveries, gaps, and
// forks — no per-caller special cases and no second source of truth.
//
// The reader is PURE: it never mutates the StreamPositionTracker and never
// touches merge-state. The caller suspends the stream on a fork and advances
// the cached position only together with a successful merge.
//
// Classification model (§10):
//
// - Order is established by the stream identity plus contiguous SIGNED
//   sequence ranges; there is no previousSegmentHash chain and no raw
//   file-hash identity anywhere.
// - Growth (a live active file that appended transactions) and sealed
//   spanning finalization (the owner sealed an active segment that had grown
//   beyond the reader's cached head) use the SAME prefix proof: identical
//   segment id and first sequence, and the exact old covered prefix of the
//   new file hashes to the cached content hash. Only transactions beyond the
//   cached frontier are new.
// - Active→sealed of one logical prefix carries IDENTICAL bytes and
//   signature (the writer does not re-sign); arriving under the sealed name
//   is a ROLE CHANGE, classified once here — never a fork, never a
//   cryptographic special case.
// - Identical range + identical content hash = duplicate/twin; the sealed
//   copy wins, the leftover active twin carries nothing new.
// - Same sequence with different content = fork (the caller suspends).
// - A missing middle range = gap (fetchable history, no regression, no
//   suspension). Stale deliveries below the cached frontier never regress.

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';

/// The classified outcome of offering verified segments for one stream.
sealed class VerifiedStreamOutcome {
  const VerifiedStreamOutcome();
}

/// The delivery extends the cached head (growth, spanning finalization, or a
/// contiguous continuation) and/or legally changes the head's role. The ONLY
/// transactions new to the caller are [newTransactions] (seq-ascending,
/// possibly empty for a finalization-only role change).
final class VerifiedStreamAdvanced extends VerifiedStreamOutcome {
  VerifiedStreamAdvanced({
    required this.head,
    required List<VerifiedSegment> acceptedSegments,
    required List<VerifiedSegment> newSegments,
    required List<SyncTransaction> newTransactions,
    required this.wasFinalizationOnly,
  }) : acceptedSegments = List.unmodifiable(acceptedSegments),
       newSegments = List.unmodifiable(newSegments),
       newTransactions = List.unmodifiable(newTransactions);

  /// The new cached head (advanced and/or role-finalized).
  final StreamHeadPosition head;

  /// Every segment of the delivery that forms the legal chain: trimmed
  /// verified history, twins/finalizations of the cached head, and the fresh
  /// continuation — in sequence order. Full materialization of an empty
  /// state replays THESE segments' transactions (covered + new) through the
  /// very same algorithm.
  final List<VerifiedSegment> acceptedSegments;

  /// The subset of [acceptedSegments] beyond the previous cached frontier.
  final List<VerifiedSegment> newSegments;

  /// Transactions with seq > the previous cached sequence (everything when
  /// there was no cached position).
  final List<SyncTransaction> newTransactions;

  /// True when the head changed only in its role (active→sealed of the same
  /// logical prefix): no new transactions.
  final bool wasFinalizationOnly;
}

/// The delivery re-verified exactly the cached head (identical content,
/// identical role): an idempotent no-op.
final class VerifiedStreamDuplicate extends VerifiedStreamOutcome {
  VerifiedStreamDuplicate({required this.kept, required List<VerifiedSegment> acceptedSegments}) : acceptedSegments = List.unmodifiable(acceptedSegments);

  final StreamHeadPosition kept;
  final List<VerifiedSegment> acceptedSegments;
}

/// The delivery is verified history entirely BELOW the cached frontier:
/// ignored, never a regression (§10).
final class VerifiedStreamStale extends VerifiedStreamOutcome {
  VerifiedStreamStale({required this.kept, required List<VerifiedSegment> acceptedSegments}) : acceptedSegments = List.unmodifiable(acceptedSegments);

  final StreamHeadPosition kept;
  final List<VerifiedSegment> acceptedSegments;
}

/// A middle sequence range is missing, or a sealed cached head was offered
/// an in-place extension (a sealed segment's continuation is a NEW segment):
/// fetchable history, not a contradiction. [acceptedSegments] holds the
/// legal prefix of the delivery (replayed by full materialization).
final class VerifiedStreamGap extends VerifiedStreamOutcome {
  VerifiedStreamGap({required this.kept, required this.expectedSeq, required this.foundSeq, this.detail, List<VerifiedSegment> acceptedSegments = const []})
    : acceptedSegments = List.unmodifiable(acceptedSegments);

  final StreamHeadPosition? kept;
  final int expectedSeq;
  final int foundSeq;
  final String? detail;
  final List<VerifiedSegment> acceptedSegments;
}

/// Same sequence with different verified content (a rewritten prefix, an
/// edited same-range history, an overlapping different identity): the
/// caller MUST suspend the stream; the cached position never regresses.
final class VerifiedStreamFork extends VerifiedStreamOutcome {
  VerifiedStreamFork({required this.kept, required this.detail, List<VerifiedSegment> acceptedSegments = const []}) : acceptedSegments = List.unmodifiable(acceptedSegments);

  final StreamHeadPosition kept;
  final String detail;
  final List<VerifiedSegment> acceptedSegments;
}

/// The batch itself is malformed (foreign stream, empty): a programming
/// error at the caller; nothing is applied.
final class VerifiedStreamInvalid extends VerifiedStreamOutcome {
  const VerifiedStreamInvalid(this.detail);

  final String detail;
}

/// The single reader. All cryptographic checks already happened in
/// SegmentCodec.readAndVerify; this class only applies the stream-level
/// position rules to the verified result.
class VerifiedStreamReader {
  const VerifiedStreamReader();

  /// The cached-head position of one verified segment.
  StreamHeadPosition headOf(VerifiedSegment segment) => StreamHeadPosition(
    lastVerifiedSeq: segment.lastSeq,
    segmentId: segment.segmentId,
    firstSeq: segment.firstSeq,
    contentHash: segment.contentHash,
    coveredBytes: segment.coveredBytes,
    isActive: !segment.isSealed,
  );

  /// Classifies [batch] (verified segments of [stream], in any order)
  /// against the [cached] position (null = no local knowledge).
  ///
  /// The result is total: exactly one outcome, carrying everything the
  /// incremental and the materialization callers need from the SAME walk.
  VerifiedStreamOutcome evaluate(StreamId stream, StreamHeadPosition? cached, List<VerifiedSegment> batch) {
    if (batch.isEmpty) {
      return const VerifiedStreamInvalid('empty batch');
    }
    for (final segment in batch) {
      if (segment.transactions.first.streamId != stream) {
        return VerifiedStreamInvalid('batch contains a segment of ${segment.transactions.first.streamId}, expected $stream');
      }
    }

    // Deterministic order. When a cached position exists, the copy
    // byte-consistent with the cached head (same segment identity, sequence
    // range, AND covered content hash) sorts FIRST — before any range
    // ordering: its legal covered prefix must be accepted for replay BEFORE
    // a contradicting delivery reports a fork, so a materialization always
    // keeps the trusted head's history. Identical content (twins/duplicates)
    // sorts sealed first so the durable copy wins the dedup.
    bool matchesCachedHead(VerifiedSegment segment) =>
        cached != null &&
        segment.segmentId == cached.segmentId &&
        segment.firstSeq == cached.firstSeq &&
        segment.lastSeq == cached.lastVerifiedSeq &&
        segment.contentHash == cached.contentHash;

    final ordered = [...batch]
      ..sort((a, b) {
        if (cached != null) {
          final aMatch = matchesCachedHead(a);
          final bMatch = matchesCachedHead(b);
          if (aMatch != bMatch) return aMatch ? -1 : 1;
        }
        final byFirst = a.firstSeq.compareTo(b.firstSeq);
        if (byFirst != 0) return byFirst;
        final byHash = a.contentHash.compareTo(b.contentHash);
        if (byHash != 0) return byHash;
        return (b.isSealed ? 1 : 0).compareTo(a.isSealed ? 1 : 0);
      });

    // Twin/duplicate dedup: same range + same verified content hash is ONE
    // logical segment delivered in more than one file (a rotation twin a
    // reader can observe transiently). The sealed copy is authoritative.
    final deduped = <VerifiedSegment>[];
    for (final segment in ordered) {
      final previous = deduped.isEmpty ? null : deduped.last;
      if (previous != null && previous.firstSeq == segment.firstSeq && previous.lastSeq == segment.lastSeq && previous.contentHash == segment.contentHash) {
        if (segment.isSealed && !previous.isSealed) {
          deduped
            ..removeLast()
            ..add(segment);
        }
        continue;
      }
      deduped.add(segment);
    }

    // Trim fully-verified leading history: segments ending below the cached
    // frontier can never change the outcome (§10), whatever the peer ships.
    // Exception: the cached head's own segment offered in its ACTIVE role is
    // never trimmed — the claimed live head ending below the cached head is
    // a shrink (a fork), not history. A SEALED file of the same segment
    // below the frontier is genuine immutable history (a partial redelivery
    // of it is a coverage gap, never a fork).
    final accepted = <VerifiedSegment>[];
    var index = 0;
    if (cached != null) {
      while (index < deduped.length &&
          deduped[index].lastSeq < cached.lastVerifiedSeq &&
          !(!deduped[index].isSealed && deduped[index].segmentId == cached.segmentId && deduped[index].firstSeq == cached.firstSeq)) {
        accepted.add(deduped[index]);
        index++;
      }
      if (index >= deduped.length) {
        return VerifiedStreamStale(kept: cached, acceptedSegments: accepted);
      }
    }

    final fresh = <VerifiedSegment>[];
    var cursor = cached;
    var roleChanged = false;

    for (; index < deduped.length; index++) {
      final segment = deduped[index];
      if (cursor == null) {
        // No cached knowledge (new stream or after a reset): the batch is
        // the baseline. The start of history cannot be validated here —
        // that is the accepted reset risk (§10).
        accepted.add(segment);
        fresh.add(segment);
        cursor = headOf(segment);
        continue;
      }
      if (segment.lastSeq < cursor.lastVerifiedSeq && !(!segment.isSealed && segment.segmentId == cursor.segmentId && segment.firstSeq == cursor.firstSeq)) {
        // Deeper verified history of another segment (or a sealed partial of
        // this one): nothing new.
        accepted.add(segment);
        continue;
      }
      if (segment.firstSeq <= cursor.lastVerifiedSeq) {
        // Overlap with the cached head: growth, spanning finalization,
        // twin/finalization, or a fork — one prefix proof decides.
        final outcome = _classifyOverlap(cursor, segment);
        switch (outcome) {
          case _OverlapGrowth(:final next):
            accepted.add(segment);
            fresh.add(segment);
            cursor = next;
          case _OverlapTwin(:final next, :final changedRole):
            accepted.add(segment);
            if (changedRole) {
              roleChanged = true;
              cursor = next;
            }
          case _OverlapGap(:final detail):
            return VerifiedStreamGap(kept: cursor, expectedSeq: cursor.lastVerifiedSeq + 1, foundSeq: segment.firstSeq, detail: detail, acceptedSegments: accepted);
          case _OverlapFork(:final detail):
            return VerifiedStreamFork(kept: cursor, detail: detail, acceptedSegments: accepted);
        }
        continue;
      }
      if (segment.firstSeq == cursor.lastVerifiedSeq + 1) {
        // Contiguous signed range: the stream identity plus the unbroken
        // sequence is the order proof — no hash chain is consulted.
        accepted.add(segment);
        fresh.add(segment);
        cursor = headOf(segment);
        continue;
      }
      return VerifiedStreamGap(kept: cursor, expectedSeq: cursor.lastVerifiedSeq + 1, foundSeq: segment.firstSeq, acceptedSegments: accepted);
    }

    if (fresh.isEmpty && !roleChanged) {
      // Everything offered was the cached head itself (or trimmed history,
      // handled above): an idempotent re-delivery.
      return VerifiedStreamDuplicate(kept: cursor!, acceptedSegments: accepted);
    }
    final previousSeq = cached?.lastVerifiedSeq ?? 0;
    final newTransactions = [for (final segment in fresh) ...segment.transactions.where((tx) => tx.seq > previousSeq)];
    return VerifiedStreamAdvanced(
      head: cursor!,
      acceptedSegments: accepted,
      newSegments: fresh,
      newTransactions: newTransactions,
      wasFinalizationOnly: fresh.isEmpty && roleChanged,
    );
  }

  _OverlapResult _classifyOverlap(StreamHeadPosition cursor, VerifiedSegment segment) {
    if (segment.segmentId != cursor.segmentId || segment.firstSeq != cursor.firstSeq) {
      // A different identity occupying the cached head's sequence range:
      // rewritten history, never a silent accept.
      return _OverlapFork(
        'same sequence range as the cached head ${cursor.segmentId} [${cursor.firstSeq}..${cursor.lastVerifiedSeq}] carries a different segment/content identity',
      );
    }
    // The previously covered bytes must be EXACTLY the new file's leading
    // prefix: any edit, truncation, or rewrite of the old content fails the
    // hash without storing the old bytes. A same-segment file SMALLER than
    // the cached covered prefix is a shrink of the head — a fork, not
    // history (the head's own segment is never trimmed, see above).
    if (segment.coveredBytes < cursor.coveredBytes || segmentContentHash(segment.fileBytes.sublist(0, cursor.coveredBytes)) != cursor.contentHash) {
      return _OverlapFork(
        'the previously covered prefix of ${cursor.segmentId} was rewritten or shrank (the leading ${cursor.coveredBytes} bytes do not hash to the cached content identity)',
      );
    }
    if (segment.lastSeq < cursor.lastVerifiedSeq) {
      // Sorting guarantees this only for deeper-history twins, already
      // handled by the caller; defensive.
      return _OverlapTwin(next: cursor, changedRole: false);
    }
    if (segment.lastSeq == cursor.lastVerifiedSeq) {
      if (segment.contentHash != cursor.contentHash) {
        return _OverlapFork('same sequence ${cursor.lastVerifiedSeq} of ${cursor.segmentId} with a different content identity');
      }
      // Identical content, identical range: duplicate or active→sealed role
      // change (the bytes and signature are identical either way).
      if (!cursor.isActive) {
        // Cached head already sealed: a leftover active twin carries
        // nothing and must not flip the role back.
        return _OverlapTwin(next: cursor, changedRole: false);
      }
      final next = headOf(segment);
      return _OverlapTwin(next: next, changedRole: next.isActive != cursor.isActive);
    }
    // lastSeq > cursor.lastVerifiedSeq: an extension of the same segment.
    if (!cursor.isActive) {
      // Sealed segments are immutable: an in-place extension is not a
      // growth. The legal continuation of a sealed head is a NEW segment
      // starting at seq ${cursor.lastVerifiedSeq + 1} — fetchable history.
      return _OverlapGap('a sealed segment cannot grow in place; the continuation is a new segment starting at seq ${cursor.lastVerifiedSeq + 1}');
    }
    // Growth (active) or spanning finalization (sealed file of a grown
    // segment): the SAME prefix proof, one code path.
    return _OverlapGrowth(next: headOf(segment));
  }
}

sealed class _OverlapResult {
  const _OverlapResult();
}

final class _OverlapGrowth extends _OverlapResult {
  const _OverlapGrowth({required this.next});

  final StreamHeadPosition next;
}

final class _OverlapTwin extends _OverlapResult {
  const _OverlapTwin({required this.next, required this.changedRole});

  final StreamHeadPosition next;
  final bool changedRole;
}

final class _OverlapGap extends _OverlapResult {
  const _OverlapGap(this.detail);

  final String detail;
}

final class _OverlapFork extends _OverlapResult {
  const _OverlapFork(this.detail);

  final String detail;
}
