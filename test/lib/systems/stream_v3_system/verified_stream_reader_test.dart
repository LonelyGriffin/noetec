// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Critical-path tests for the SINGLE VerifiedStreamReader
// (openspec/reference/sync-transactions-v3.md §9–§11): baseline bootstrap,
// contiguous continuations, stale deliveries, duplicates, missing middle
// gaps, same-seq forks, active growth, sealed spanning finalization,
// rotation twins, and the active→sealed role change — ONE algorithm shared
// by the incremental pipeline, the state rebuilder, and the bind-time full
// materialization (the equivalence is asserted directly).

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/stream_v3_system/verified_stream_reader.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';

final _crypto = CryptoServiceImpl();
final _streamId = StreamId('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
const _reader = VerifiedStreamReader();

SyncTransaction _tx(int seq, {String variant = 'tx'}) => SyncTransaction(
  streamId: _streamId,
  seq: seq,
  hlcKey: '${1700000000000 + seq}-${seq.toRadixString(16).padLeft(4, '0')}-a1b2c3d4',
  parents: [for (var p = 1; p < seq; p++) TransactionId(_streamId, p)],
  changes: [
    CreateBlockChange(
      blockId: 'block-$seq',
      type: 'paragraph',
      parentId: null,
      orderKey: 'n',
      content: [
        {'type': 'text', 'text': '$variant $seq'},
      ],
    ),
  ],
);

final class _Keys {
  const _Keys(this.private, this.public);

  final String private;
  final String public;

  static Future<_Keys> generate() async {
    final key = await _crypto.deriveIdentityKeyPair(Uint8List(32));
    return _Keys(key.privateKeyBase64Url, key.publicKeyBase64Url);
  }
}

/// Builds and verifies one segment file containing seq [from]..[to].
/// [role] is the file name the bytes are read under: active or sealed — the
/// bytes themselves are identical for one logical prefix.
Future<VerifiedSegment> _segment(_Keys keys, int from, int to, {required bool sealed, String segmentId = 'seg-x', String variant = 'tx'}) async {
  final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: segmentId, privateKeyBase64Url: keys.private, crypto: _crypto);
  List<int> bytes = const [];
  for (var seq = from; seq <= to; seq++) {
    bytes = await writer.append(_tx(seq, variant: variant));
  }
  if (sealed) bytes = await writer.finalize();
  final result = await const SegmentCodec().readAndVerify(
    bytes,
    SegmentReadRequest(streamId: _streamId, segmentId: segmentId, publicKeyBase64Url: keys.public, sealedFile: sealed, expectedStartSeq: from),
    _crypto,
  );
  expect(result, isA<SegmentReadValid>(), reason: result is SegmentReadInvalid ? result.rejection.toString() : null);
  return (result as SegmentReadValid).segment;
}

/// Rebuilds the owner writer of a verified segment from its transactions,
/// so the exact same content can be published again under the other role.
Future<VerifiedSegment> _twin(_Keys keys, VerifiedSegment segment, {required bool sealed}) async {
  final owner = SegmentOwnerWriter(
    streamId: _streamId,
    segmentId: segment.segmentId,
    privateKeyBase64Url: keys.private,
    crypto: _crypto,
    entries: segment.transactions.map((t) => SegmentOutboxEntry.encode(t, const SyncTransactionCodec())).toList(),
  );
  final bytes = sealed ? await owner.finalize() : await owner.resealActive();
  final result = await const SegmentCodec().readAndVerify(
    bytes,
    SegmentReadRequest(streamId: _streamId, segmentId: segment.segmentId, publicKeyBase64Url: keys.public, sealedFile: sealed, expectedStartSeq: segment.firstSeq),
    _crypto,
  );
  expect(result, isA<SegmentReadValid>());
  return (result as SegmentReadValid).segment;
}

StreamHeadPosition _headOf(VerifiedSegment segment) => _reader.headOf(segment);

void main() {
  test('baseline bootstrap accepts the start of history (reset risk); continuation needs only the contiguous signed range', () async {
    final keys = await _Keys.generate();

    final first = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final base = _reader.evaluate(_streamId, null, [first]);
    expect(base, isA<VerifiedStreamAdvanced>());
    expect((base as VerifiedStreamAdvanced).head.lastVerifiedSeq, 2);
    expect(base.newTransactions.map((tx) => tx.seq), [1, 2]);

    // No hash chain: the next segment starts at the next sequence under the
    // same stream key and that IS the order proof.
    final next = await _segment(keys, 3, 4, sealed: false, segmentId: 'seg-0002');
    final accepted = _reader.evaluate(_streamId, base.head, [next]);
    expect(accepted, isA<VerifiedStreamAdvanced>());
    expect((accepted as VerifiedStreamAdvanced).head.lastVerifiedSeq, 4);
    expect(accepted.newTransactions.map((tx) => tx.seq), [3, 4]);

    // The old head is now stale relative to the new position.
    final stale = _reader.evaluate(_streamId, accepted.head, [first]);
    expect(stale, isA<VerifiedStreamStale>());
    expect((stale as VerifiedStreamStale).kept.lastVerifiedSeq, 4);
  });

  test('exact duplicate of the cached head is an idempotent no-op', () async {
    final keys = await _Keys.generate();
    final first = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final advanced = _reader.evaluate(_streamId, null, [first]) as VerifiedStreamAdvanced;

    expect(_reader.evaluate(_streamId, advanced.head, [first]), isA<VerifiedStreamDuplicate>());
  });

  test('missing middle segment is a gap; delivering it first relinks the tail without any reset', () async {
    final keys = await _Keys.generate();
    final first = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final cached = _headOf(first);

    // 3..4 missing: 5..6 cannot continue the cached head.
    final later = await _segment(keys, 5, 6, sealed: false, segmentId: 'seg-0003');
    final gap = _reader.evaluate(_streamId, cached, [later]);
    expect(gap, isA<VerifiedStreamGap>());
    expect((gap as VerifiedStreamGap).expectedSeq, 3);

    // Deliver the missing middle: contiguous from the cached head.
    final middle = await _segment(keys, 3, 4, sealed: true, segmentId: 'seg-0002');
    final accepted = _reader.evaluate(_streamId, cached, [middle]);
    expect(accepted, isA<VerifiedStreamAdvanced>());
    expect((accepted as VerifiedStreamAdvanced).head.lastVerifiedSeq, 4);

    // 5..6 continues the new head.
    expect(_reader.evaluate(_streamId, accepted.head, [later]), isA<VerifiedStreamAdvanced>());
  });

  test('same seq with different content is a fork; the caller suspends and never regresses', () async {
    final keys = await _Keys.generate();
    final first = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final cached = _headOf(first);

    // Same range, different content and key: rewritten history.
    final rivalKeys = await _Keys.generate();
    final rival = await _segment(rivalKeys, 1, 2, sealed: true, segmentId: 'seg-rival');
    final fork = _reader.evaluate(_streamId, cached, [rival]);
    expect(fork, isA<VerifiedStreamFork>());
    expect((fork as VerifiedStreamFork).kept.lastVerifiedSeq, 2);

    // Same range, same key, edited prefix: still a fork.
    final edited = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001', variant: 'rewritten');
    expect(_reader.evaluate(_streamId, cached, [edited]), isA<VerifiedStreamFork>());
  });

  test('active growth applies only the suffix beyond the cached frontier (one prefix proof)', () async {
    final keys = await _Keys.generate();
    final active = await _segment(keys, 1, 2, sealed: false, segmentId: 'seg-0001');
    final cached = _headOf(active);

    final grown = await _segment(keys, 1, 4, sealed: false, segmentId: 'seg-0001');
    final outcome = _reader.evaluate(_streamId, cached, [grown]);
    expect(outcome, isA<VerifiedStreamAdvanced>());
    final advanced = outcome as VerifiedStreamAdvanced;
    expect(advanced.newTransactions.map((tx) => tx.seq), [3, 4]);
    expect(advanced.head.lastVerifiedSeq, 4);
    expect(advanced.head.isActive, isTrue);

    // Identical re-delivery is a duplicate.
    expect(_reader.evaluate(_streamId, advanced.head, [grown]), isA<VerifiedStreamDuplicate>());

    // A shrink contradicts the cached active head: fork.
    final shrunk = await _segment(keys, 1, 2, sealed: false, segmentId: 'seg-0001');
    final mid = _reader.evaluate(_streamId, _headOf(await _segment(keys, 1, 4, sealed: false, segmentId: 'seg-0001')), [shrunk]);
    expect(mid, isA<VerifiedStreamFork>());

    // A rewritten previously covered prefix: fork.
    final rewritten = await _segment(keys, 1, 4, sealed: false, segmentId: 'seg-0001', variant: 'rewritten');
    expect(_reader.evaluate(_streamId, cached, [rewritten]), isA<VerifiedStreamFork>());
  });

  test('sealed spanning finalization uses the SAME prefix proof as growth: seal mid-segment, no reset, no fork', () async {
    final keys = await _Keys.generate();
    // The reader cached the active head at seq 3 while the owner kept
    // appending (to 6) and then sealed the whole segment.
    final activeHead = await _segment(keys, 1, 3, sealed: false, segmentId: 'seg-0001');
    final spanning = await _segment(keys, 1, 6, sealed: true, segmentId: 'seg-0001');

    final outcome = _reader.evaluate(_streamId, _headOf(activeHead), [spanning]);
    expect(outcome, isA<VerifiedStreamAdvanced>());
    final advanced = outcome as VerifiedStreamAdvanced;
    expect(advanced.newTransactions.map((tx) => tx.seq), [4, 5, 6]);
    expect(advanced.head.lastVerifiedSeq, 6);
    expect(advanced.head.isActive, isFalse, reason: 'the head is now the sealed file');
  });

  test('active→sealed of one logical prefix is a role change only: identical bytes and signature, never a fork', () async {
    final keys = await _Keys.generate();
    final active = await _segment(keys, 1, 2, sealed: false, segmentId: 'seg-0001');
    final sealed = await _twin(keys, active, sealed: true);
    expect(sealed.fileBytes, orderedEquals(active.fileBytes), reason: 'finalization does not re-sign');
    expect(sealed.seal.signature, active.seal.signature);

    final cached = _headOf(active);
    final outcome = _reader.evaluate(_streamId, cached, [sealed]);
    expect(outcome, isA<VerifiedStreamAdvanced>());
    final advanced = outcome as VerifiedStreamAdvanced;
    expect(advanced.wasFinalizationOnly, isTrue);
    expect(advanced.newTransactions, isEmpty);
    expect(advanced.head.isActive, isFalse);
    expect(advanced.head.contentHash, cached.contentHash);

    // A leftover ACTIVE twin of the now-sealed head is a duplicate and must
    // not flip the role back.
    final twin = await _twin(keys, active, sealed: false);
    final dup = _reader.evaluate(_streamId, advanced.head, [twin]);
    expect(dup, isA<VerifiedStreamDuplicate>());
    expect((dup as VerifiedStreamDuplicate).kept.isActive, isFalse);
  });

  test('a sealed partial of the cached segment below the frontier is history (stale), while an active shrink is a fork', () async {
    final keys = await _Keys.generate();
    final activeHead = await _segment(keys, 1, 5, sealed: false, segmentId: 'seg-0001');
    final cached = _headOf(activeHead);

    // Partial redelivery: only a sealed prefix of the same segment arrives
    // (Dropbox-style partial sync). Genuine signed history: stale, never a
    // fork — the missing tail is fetchable (a coverage gap at materialize).
    final sealedPrefix = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final stale = _reader.evaluate(_streamId, cached, [sealedPrefix]);
    expect(stale, isA<VerifiedStreamStale>());

    // The SAME range offered as the live ACTIVE file is a shrink of the
    // cached live head: a fork.
    final activePrefix = await _segment(keys, 1, 2, sealed: false, segmentId: 'seg-0001');
    expect(_reader.evaluate(_streamId, cached, [activePrefix]), isA<VerifiedStreamFork>());
  });

  test('a sealed head cannot grow in place: the continuation is a new segment (gap, not a fork)', () async {
    final keys = await _Keys.generate();
    final sealed = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final cached = _headOf(sealed);

    final extension = await _segment(keys, 1, 4, sealed: true, segmentId: 'seg-0001');
    final outcome = _reader.evaluate(_streamId, cached, [extension]);
    expect(outcome, isA<VerifiedStreamGap>());

    // The legal continuation: a new segment starting at the next sequence.
    final continuation = await _segment(keys, 3, 4, sealed: false, segmentId: 'seg-0002');
    expect(_reader.evaluate(_streamId, cached, [continuation]), isA<VerifiedStreamAdvanced>());
  });

  test('rotation twins (sealed + leftover active of identical content) dedup to the sealed copy', () async {
    final keys = await _Keys.generate();
    final sealed = await _segment(keys, 1, 4, sealed: true, segmentId: 'seg-0001');
    final activeTwin = await _twin(keys, sealed, sealed: false);
    final continuation = await _segment(keys, 5, 6, sealed: false, segmentId: 'seg-0002');

    // The delivery still shows both the sealed file and its leftover active
    // twin (deletion has not reached every peer yet).
    final outcome = _reader.evaluate(_streamId, null, [sealed, activeTwin, continuation]);
    expect(outcome, isA<VerifiedStreamAdvanced>());
    final advanced = outcome as VerifiedStreamAdvanced;
    expect(advanced.newSegments.map((segment) => segment.segmentId), ['seg-0001', 'seg-0002']);
    expect(advanced.newSegments.first.isSealed, isTrue, reason: 'the sealed copy is authoritative');
    expect(advanced.head.lastVerifiedSeq, 6);

    // The lone twin afterwards is below the frontier: stale, never a fork.
    expect(_reader.evaluate(_streamId, advanced.head, [activeTwin]), isA<VerifiedStreamStale>());
  });

  test('multi-segment full-history delivery: trim history, legal finalization, continuation — one batch', () async {
    final keys = await _Keys.generate();
    final seg1 = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final seg2 = await _segment(keys, 3, 4, sealed: true, segmentId: 'seg-0002');
    final activeA = await _segment(keys, 5, 6, sealed: false, segmentId: 'seg-0003');

    final round1 = _reader.evaluate(_streamId, null, [seg1, seg2, activeA]) as VerifiedStreamAdvanced;
    expect(round1.head.lastVerifiedSeq, 6);
    expect(round1.head.isActive, isTrue);

    // The owner rotates: the cached active segment is sealed and a new
    // active segment continues the stream.
    final seg3 = await _twin(keys, activeA, sealed: true);
    final activeB = await _segment(keys, 7, 8, sealed: false, segmentId: 'seg-0004');

    // FULL-HISTORY delivery (everything, not just the new head): the old
    // segments below the frontier are trimmed, the cached head is legally
    // finalized, and the continuation is applied.
    final round2 = _reader.evaluate(_streamId, round1.head, [seg1, seg2, seg3, activeB]);
    expect(round2, isA<VerifiedStreamAdvanced>());
    final advanced = round2 as VerifiedStreamAdvanced;
    expect(advanced.newSegments.map((segment) => segment.segmentId), ['seg-0004']);
    expect(advanced.head.lastVerifiedSeq, 8);
    // The accepted chain carries every segment; the cached-consistent head
    // copy (seg-0003) leads the walk order, the rest stays sequence-ordered.
    expect(advanced.acceptedSegments.map((segment) => segment.segmentId).toList()..sort(), [
      'seg-0001',
      'seg-0002',
      'seg-0003',
      'seg-0004',
    ], reason: 'the whole legal chain is carried for full materialization');
    expect(advanced.acceptedSegments.first.segmentId, 'seg-0003', reason: 'the trusted head copy is accepted first');
  });

  test('full-history redelivery against a cached position: trim, skip the cached head, apply the tail', () async {
    final keys = await _Keys.generate();
    final seg1 = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final seg2 = await _segment(keys, 3, 4, sealed: true, segmentId: 'seg-0002');
    final active = await _segment(keys, 5, 6, sealed: false, segmentId: 'seg-0003');

    final cached = _headOf(seg2); // the device saw 3..4 last
    final round = _reader.evaluate(_streamId, cached, [seg1, seg2, active]);
    expect(round, isA<VerifiedStreamAdvanced>());
    final advanced = round as VerifiedStreamAdvanced;
    expect(advanced.newSegments.map((segment) => segment.segmentId), ['seg-0003']);
    expect(advanced.head.lastVerifiedSeq, 6);
    expect(advanced.newTransactions.map((tx) => tx.seq), [5, 6]);

    // Pure redelivery of everything now verified is a duplicate, not a gap;
    // history below the frontier alone is stale (§10).
    expect(_reader.evaluate(_streamId, advanced.head, [seg1, seg2, active]), isA<VerifiedStreamDuplicate>());
    expect(_reader.evaluate(_streamId, advanced.head, [seg1, seg2]), isA<VerifiedStreamStale>());
  });

  test('incremental pipeline and full materialize agree: same accepted chain, same new transactions, same merge-state', () async {
    final keys = await _Keys.generate();
    final seg1 = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final activeA = await _segment(keys, 3, 4, sealed: false, segmentId: 'seg-0002');

    // Incremental: two rounds.
    final r1 = _reader.evaluate(_streamId, null, [seg1]) as VerifiedStreamAdvanced;
    final r2 = _reader.evaluate(_streamId, r1.head, [activeA]) as VerifiedStreamAdvanced;

    // Full materialization of the SAME bytes into an empty state, with the
    // cached position seeded (as bind does after a restart).
    final seeded = StreamPositionTracker()..advanceTo(_streamId, r1.head);
    final materialized = SyncStateRebuilder().materialize({
      _streamId: [seg1, activeA],
    }, tracker: seeded);

    // The empty state needed the covered history replayed too.
    expect(materialized.state.transactions.keys.toSet(), {for (var seq = 1; seq <= 4; seq++) TransactionId(_streamId, seq).canonical});

    // The incremental path applied exactly the new transactions; both
    // converge on the identical merge-state (§1).
    final incrementalState = MergeState();
    final engine = MergeEngine();
    for (final tx in [...r1.newTransactions, ...r2.newTransactions]) {
      expect(engine.apply(incrementalState, tx).status, ApplyStatus.applied);
    }
    expect(canonicalJson.encode(incrementalState.canonicalSnapshot()), canonicalJson.encode(materialized.state.canonicalSnapshot()));

    // Positions after materialization: unchanged protection knowledge.
    expect(materialized.tracker.positionOf(_streamId)!.lastVerifiedSeq, r1.head.lastVerifiedSeq, reason: 'materialize never advances the cached position');
  });

  test('a gap mid-delivery materializes only the covered prefix and reports the gap', () async {
    final keys = await _Keys.generate();
    final seg1 = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final seg3 = await _segment(keys, 5, 6, sealed: false, segmentId: 'seg-0003');

    final outcome = _reader.evaluate(_streamId, null, [seg1, seg3]);
    expect(outcome, isA<VerifiedStreamGap>());
    final gap = outcome as VerifiedStreamGap;
    expect(gap.expectedSeq, 3);
    expect(gap.acceptedSegments.map((segment) => segment.segmentId), ['seg-0001']);

    final materialized = SyncStateRebuilder().materialize({
      _streamId: [seg1, seg3],
    });
    expect(materialized.state.transactions.keys, [TransactionId(_streamId, 1).canonical, TransactionId(_streamId, 2).canonical]);
    expect(materialized.rejections.single, contains('gap'));
  });

  test('a fork suspends the real tracker in materialize and quarantines the contradicting tail', () async {
    final keys = await _Keys.generate();
    final seg1 = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001');
    final edited = await _segment(keys, 1, 2, sealed: true, segmentId: 'seg-0001', variant: 'rewritten');

    final seeded = StreamPositionTracker()..advanceTo(_streamId, _headOf(seg1));
    final materialized = SyncStateRebuilder().materialize({
      _streamId: [seg1, edited],
    }, tracker: seeded);
    expect(materialized.tracker.isSuspended(_streamId), isTrue);
    expect(materialized.state.transactions.length, 2, reason: 'the original covered prefix still materializes');
    expect(materialized.rejections.any((rejection) => rejection.contains('fork')), isTrue);
  });

  test('the cached-consistent head copy is accepted BEFORE an early rewritten full history reports the fork', () async {
    final keys = await _Keys.generate();
    // The device saw a rotated mid-stream head [6..10] (its own segment).
    final trustedHead = await _segment(keys, 6, 10, sealed: true, segmentId: 'seg-0002');
    final cached = _headOf(trustedHead);

    // Full-history delivery whose early range was rewritten: [1..10] with
    // different content in the same overlapping range. The copy consistent
    // with the cached head must be accepted FIRST, so the fork carries the
    // trusted covered prefix for replay.
    final rewrittenHistory = await _segment(keys, 1, 10, sealed: true, segmentId: 'seg-rewritten', variant: 'rewritten');

    final outcome = _reader.evaluate(_streamId, cached, [rewrittenHistory, trustedHead]);
    expect(outcome, isA<VerifiedStreamFork>());
    final fork = outcome as VerifiedStreamFork;
    expect(fork.kept.lastVerifiedSeq, 10);
    expect(
      fork.acceptedSegments.any((segment) => segment.segmentId == 'seg-0002' && segment.contentHash == cached.contentHash),
      isTrue,
      reason: 'the cached-consistent head copy is accepted before the contradiction',
    );

    // Materialize with the below-frontier history [1..5] already in the
    // state (the bind case): the trusted head's covered prefix replays on
    // top and the stream suspends — the rewritten bytes never apply.
    final prefix = await _segment(keys, 1, 5, sealed: true, segmentId: 'seg-0001');
    final withPrefix = SyncStateRebuilder().materialize({
      _streamId: [prefix],
    }).state;
    expect(withPrefix.transactions.length, 5);

    final seeded = StreamPositionTracker()..advanceTo(_streamId, cached);
    final materialized = SyncStateRebuilder().materialize(
      {
        _streamId: [rewrittenHistory, trustedHead],
      },
      into: withPrefix,
      tracker: seeded,
    );
    expect(materialized.tracker.isSuspended(_streamId), isTrue);
    expect(materialized.state.transactions.keys.toSet(), {
      for (var seq = 1; seq <= 10; seq++) TransactionId(_streamId, seq).canonical,
    }, reason: 'the trusted covered prefix materializes over the existing history, never the rewritten bytes');
    expect(materialized.rejections.any((rejection) => rejection.contains('fork')), isTrue);
  });

  test('full valid history with a cached mid head plus a tail is still accepted wholesale', () async {
    final keys = await _Keys.generate();
    final prefix = await _segment(keys, 1, 5, sealed: true, segmentId: 'seg-0001');
    final headCopy = await _segment(keys, 6, 10, sealed: true, segmentId: 'seg-0002');
    final tail = await _segment(keys, 11, 12, sealed: false, segmentId: 'seg-0003');
    final cached = _headOf(headCopy);

    // Delivery in adversarial order: the trusted head copy must sort first,
    // the below-frontier prefix is history, and the tail continues the head.
    final outcome = _reader.evaluate(_streamId, cached, [tail, headCopy, prefix]);
    expect(outcome, isA<VerifiedStreamAdvanced>());
    final advanced = outcome as VerifiedStreamAdvanced;
    expect(advanced.head.lastVerifiedSeq, 12);
    expect(
      advanced.acceptedSegments.any((segment) => segment.segmentId == 'seg-0002' && segment.contentHash == cached.contentHash),
      isTrue,
      reason: 'the trusted head is accepted first',
    );
    expect(advanced.newTransactions.map((tx) => tx.seq), orderedEquals([11, 12]), reason: 'the semantic sequence order of transactions is unchanged');
    final materialized = SyncStateRebuilder().materialize({
      _streamId: [tail, headCopy, prefix],
    }, tracker: StreamPositionTracker()..advanceTo(_streamId, cached));
    expect(materialized.state.transactions.length, 12, reason: 'the full valid history materializes');
    expect(materialized.rejections, isEmpty);
    expect(materialized.coverageGaps, isEmpty);
  });
}
