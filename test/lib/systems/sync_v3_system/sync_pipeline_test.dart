// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Critical-path integration: real two-folder sync through
// FileSyncTransport (openspec/reference/sync-transactions-v3.md §10, §14;
// openspec/specs/saved-synchronization/spec.md). Covers the good path in both directions, live active growth,
// stale rollback (fork suspension without regression), torn/partial
// delivery, missing middle segments, unauthorized streams, tampered seals,
// segment rotation and cached-head reads, drift warnings, and canonical
// snapshot equivalence. Also the self-review regressions: positions
// advance only with a fully successful merge (with retries that later
// succeed), read-only users are rejected, an active conflict never picks
// a winner, drift warnings are reported once per transaction, registries
// refresh every round (revoke wins, older revisions never roll back,
// missing users.json fails closed), and an unavailable causal history
// stays pending without aborting other streams. Not an exhaustive matrix.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_authorization.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/journal_test_vault.dart';
import 'sync_v3_harness.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('noetec-sync-pipeline-');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  /// [bOwnStreamId] overrides the stream B's pipeline treats as its own
  /// (skipped during sync); tests that publish streamA2 from vault A need
  /// an own-stream id that is not one of the published streams.
  Future<
    ({
      TestJournalVault a,
      TestJournalVault b,
      SyncPipeline bFromA,
      SyncPipeline aFromB,
      MergeState stateB,
      MergeState stateA,
      StreamPositionTracker trackerB,
      StreamPositionTracker trackerA,
    })
  >
  twoVaults({StreamId? bOwnStreamId}) async {
    final registries = await buildRegistries();
    final a = await createVault(temp, 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final b = await createVault(temp, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final stateA = MergeState();
    final stateB = MergeState();
    final trackerA = StreamPositionTracker();
    final trackerB = StreamPositionTracker();
    final regA = await loadRegistries(a);
    final regB = await loadRegistries(b);
    return (
      a: a,
      b: b,
      stateA: stateA,
      stateB: stateB,
      trackerA: trackerA,
      trackerB: trackerB,
      aFromB: SyncPipeline(
        crypto: crypto,
        transport: FileSyncTransport(remoteSyncRoot: b.syncRoot),
        ownStreamId: streamA1,
        registries: regA,
      ),
      bFromA: SyncPipeline(
        crypto: crypto,
        transport: FileSyncTransport(remoteSyncRoot: a.syncRoot),
        ownStreamId: bOwnStreamId ?? streamA2,
        registries: regB,
      ),
    );
  }

  final dummyOwnStream = StreamId(userA, 'dddddddd-bbbb-cccc-dddd-eeeeeeeeeeee');

  SyncTransaction fieldTx(StreamId stream, int seq, String block, List<ValueVersionId> base, Object? value, List<TransactionId> parents, int ms) {
    return SyncTransaction(
      streamId: stream,
      seq: seq,
      hlcKey: hlc(ms).toKey(),
      parents: parents,
      changes: [FieldValueChange(blockId: block, field: 'content', base: base, version: ValueVersionId(TransactionId(stream, seq), 0), value: value, policy: 'conflict')],
    );
  }

  test('two-folder good path: B applies A\'s stream, A applies B\'s, second round is idempotent', () async {
    final v = await twoVaults();
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 3));

    final round1 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.failures, isEmpty, reason: round1.failures.map((f) => f.toString()).join('; '));
    expect(round1.appliedTransactions, 3);
    expect(v.stateB.blocks['page-1'], isNotNull);
    expect(v.stateB.transactions.length, 3);

    // B publishes its own stream; A syncs it.
    await v.b.publishActive(streamA2, buildTransactions(streamA2, 'page-2', 2));
    final round2 = await v.aFromB.runRound(v.stateA, v.trackerA);
    expect(round2.failures, isEmpty);
    expect(round2.appliedTransactions, 2);
    expect(v.stateA.blocks['page-2'], isNotNull);

    // Repeat rounds are no-ops (duplicate delivery is idempotent, §10).
    final round3 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round3.appliedTransactions, 0);
    expect(round3.streams.single.status, StreamSyncStatus.upToDate);
    expect(v.stateB.transactions.length, 3);
  });

  test('live active growth: appended transactions arrive without a reset', () async {
    final v = await twoVaults();
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 2));
    final round1 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.appliedTransactions, 2);
    expect(v.trackerB.positionOf(streamA1)!.isActiveHead, isTrue);

    // The owner appends in place: same file, extended prefix.
    final writer = SegmentOwnerWriter(streamId: streamA1, segmentId: 'seg-0001', privateKeyBase64Url: v.a.ownerKeys.privateKeyBase64Url, crypto: crypto);
    var bytes = <int>[];
    for (final tx in buildTransactions(streamA1, 'page-1', 4)) {
      bytes = await writer.append(tx);
    }
    await IoSegmentPublisherForTest.publish(v.a, streamA1, 'seg-0001', bytes);

    final round2 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round2.failures, isEmpty, reason: round2.failures.map((f) => f.toString()).join('; '));
    expect(round2.appliedTransactions, 2, reason: 'only the new suffix applies');
    expect(v.stateB.transactions.length, 4);
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 4);
    expect(v.trackerB.isSuspended(streamA1), isFalse);
  });

  test('stale rollback of the active file is a fork: stream suspended, verified state kept', () async {
    final v = await twoVaults();
    final txs = buildTransactions(streamA1, 'page-1', 3);
    await v.a.publishActive(streamA1, txs);

    final round1 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.appliedTransactions, 3);
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 3);

    // The shared copy is rolled back to an earlier two-transaction file
    // (every available copy consistently stale — the accepted v1 risk).
    // Replacing the active file with a shortened prefix is a fork.
    final writer = SegmentOwnerWriter(streamId: streamA1, segmentId: 'seg-0001', privateKeyBase64Url: v.a.ownerKeys.privateKeyBase64Url, crypto: crypto);
    var oldBytes = <int>[];
    for (final tx in txs.sublist(0, 2)) {
      oldBytes = await writer.append(tx);
    }
    await File(p.join(v.a.streamDir(streamA1), activeSegmentFileName('seg-0001'))).writeAsBytes(oldBytes);

    final round2 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round2.streams.single.status, StreamSyncStatus.suspended);
    expect(v.trackerB.isSuspended(streamA1), isTrue);
    // Local verified state did not regress: all three transactions remain.
    expect(v.stateB.transactions.length, 3);
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 3);
  });

  test('torn active delivery is rejected and changes nothing', () async {
    final v = await twoVaults();
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 2));
    final file = File(p.join(v.a.streamDir(streamA1), activeSegmentFileName('seg-0001')));
    final full = await file.readAsBytes();

    // Torn final line: drop the trailing LF.
    await file.writeAsBytes(full.sublist(0, full.length - 1));
    final round = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round.appliedTransactions, 0);
    expect(v.stateB.transactions, isEmpty);
    expect(round.failures.any((failure) => failure.reason.contains('torn') || failure.reason.contains('LF')), isTrue);
  });

  test('missing middle segment: gap is reported, no partial application', () async {
    final v = await twoVaults();
    final txs = buildTransactions(streamA1, 'page-1', 8);
    await v.a.publishSealed(streamA1, txs.sublist(0, 2), segmentId: 'seg-0001');
    await v.a.publishSealed(streamA1, txs.sublist(4, 6), segmentId: 'seg-0002');
    final round = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round.failures, isNotEmpty);
    expect(round.appliedTransactions, 0);
    expect(v.stateB.transactions, isEmpty);
    expect(v.trackerB.positionOf(streamA1), isNull);
  });

  test('stream from a user/device absent from the registries is not applied', () async {
    final v = await twoVaults();
    // userB--devX has no registry records at all.
    final foreignKeys = await crypto.generateEd25519KeyPair();
    final foreignVault = ForeignJournalVault(v.a, (publicKeyBase64Url: foreignKeys.publicKeyBase64Url, privateKeyBase64Url: foreignKeys.privateKeyBase64Url));
    await foreignVault.publishActive(streamBX, buildTransactions(streamBX, 'page-x', 1));

    final round = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round.appliedTransactions, 0);
    expect(v.stateB.transactions, isEmpty);
    expect(round.streams.any((summary) => summary.status == StreamSyncStatus.unauthorized), isTrue);
    expect(round.failures.any((failure) => failure.source == streamBX.canonical), isTrue);
  });

  test('tampered seal signature is rejected with source and reason', () async {
    final v = await twoVaults();
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 2));
    final file = File(p.join(v.a.streamDir(streamA1), activeSegmentFileName('seg-0001')));
    final full = await file.readAsBytes();
    full[full.length - 3] = full[full.length - 3] == 0x61 ? 0x62 : 0x61; // corrupt the seal line
    await file.writeAsBytes(full);

    final round = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round.appliedTransactions, 0);
    expect(v.stateB.transactions, isEmpty);
    expect(round.failures, isNotEmpty);
    expect(round.failures.first.source, contains(streamA1.canonical));
  });

  test('segment rotation after a cached active head: finalization plus continuation, no false fork', () async {
    final v = await twoVaults();
    final txs = buildTransactions(streamA1, 'page-1', 4);
    await v.a.publishActive(streamA1, txs.sublist(0, 2), segmentId: 'seg-0001');

    final round1 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.appliedTransactions, 2);
    expect(v.trackerB.positionOf(streamA1)!.isActiveHead, isTrue);

    // The owner seals the first segment and continues in a new active one.
    // The order proof for the continuation is the contiguous signed
    // sequence range — there is no hash chain to link.
    await v.a.publishSealed(streamA1, txs.sublist(0, 2), segmentId: 'seg-0001');
    await File(p.join(v.a.streamDir(streamA1), activeSegmentFileName('seg-0001'))).delete();
    await v.a.publishActive(streamA1, txs.sublist(2), segmentId: 'seg-0002');

    final round2 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round2.failures, isEmpty, reason: round2.failures.map((f) => f.toString()).join('; '));
    expect(round2.appliedTransactions, 2);
    expect(v.stateB.transactions.length, 4);
    expect(v.trackerB.isSuspended(streamA1), isFalse);
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 4);
  });

  test('an ordinary round does not re-read sealed history below the cached head', () async {
    final v = await twoVaults();
    final counting = _CountingTransport(FileSyncTransport(remoteSyncRoot: v.a.syncRoot));
    final bFromA = SyncPipeline(crypto: crypto, transport: counting, ownStreamId: streamA2, registries: await loadRegistries(v.b));

    final txs = buildTransactions(streamA1, 'page-1', 5);
    await v.a.publishSealed(streamA1, txs.sublist(0, 2), segmentId: 'seg-0001');
    await v.a.publishActive(streamA1, txs.sublist(2, 4), segmentId: 'seg-0002');

    final round1 = await bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.failures, isEmpty, reason: round1.failures.map((f) => f.toString()).join('; '));
    expect(round1.appliedTransactions, 4);
    expect(v.trackerB.positionOf(streamA1)!.segmentId, 'seg-0002');
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 4);

    // A round with nothing new must not re-read sealed history: the only
    // file at/above the cached frontier is the head itself (re-verified to
    // detect growth); everything below it stays unread.
    counting.fetches.clear();
    final round2 = await bFromA.runRound(v.stateB, v.trackerB);
    expect(round2.appliedTransactions, 0);
    expect(round2.streams.single.status, StreamSyncStatus.upToDate);
    expect(counting.fetches, [
      '${streamA1.canonical}/${activeSegmentFileName('seg-0002')}',
    ], reason: 'an ordinary round re-verifies at most the cached head; sealed history below the frontier is never re-read');

    // Live growth of the cached head still arrives — only the head file is
    // read, the sealed prefix below the frontier stays unread.
    final writer = SegmentOwnerWriter(streamId: streamA1, segmentId: 'seg-0002', privateKeyBase64Url: v.a.ownerKeys.privateKeyBase64Url, crypto: crypto);
    var bytes = <int>[];
    for (final tx in txs.sublist(2, 5)) {
      bytes = await writer.append(tx);
    }
    await IoSegmentPublisherForTest.publish(v.a, streamA1, 'seg-0002', bytes);

    counting.fetches.clear();
    final round3 = await bFromA.runRound(v.stateB, v.trackerB);
    expect(round3.failures, isEmpty, reason: round3.failures.map((f) => f.toString()).join('; '));
    expect(round3.appliedTransactions, 1, reason: 'only the new suffix applies');
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 5);
    expect(counting.fetches, ['${streamA1.canonical}/${activeSegmentFileName('seg-0002')}']);
  });

  test('future-dated transaction applies and reports a drift warning', () async {
    final v = await twoVaults();
    final future = DateTime.now().millisecondsSinceEpoch + 10 * 60 * 1000;
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 2, futureMs: future));

    final round = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round.appliedTransactions, 2, reason: 'drift never excludes a transaction (§9.1)');
    expect(round.driftWarnings, hasLength(1));
    expect(round.driftWarnings.single.transactionId.canonical, endsWith('#2'));
    expect(v.stateB.blocks['page-1'], isNotNull);
  });

  test('canonical snapshot of the synced state is byte-identical across devices', () async {
    final v = await twoVaults();
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 3));
    await v.bFromA.runRound(v.stateB, v.trackerB);

    // A replays its own journal locally (rebuild path on device A).
    final rebuiltA = MergeState();
    final trackerA = StreamPositionTracker();
    final segments = <StreamId, List<VerifiedSegment>>{};
    final dir = Directory(v.a.streamDir(streamA1));
    for (final entity in dir.listSync()) {
      if (entity is File && entity.path.endsWith('.active.jsonl')) {
        final result = await const SegmentCodec().readAndVerify(
          await entity.readAsBytes(),
          SegmentReadRequest(streamId: streamA1, segmentId: 'seg-0001', publicKeyBase64Url: v.a.ownerKeys.publicKeyBase64Url, sealedFile: false),
          crypto,
        );
        segments[streamA1] = [(result as SegmentReadValid).segment];
      }
    }
    final rebuild = SyncStateRebuilder().rebuild(segments, into: rebuiltA, tracker: trackerA);
    expect(rebuild.rejections, isEmpty);

    final snapshotA = canonicalJson.encode(rebuiltA.canonicalSnapshot());
    final snapshotB = canonicalJson.encode(v.stateB.canonicalSnapshot());
    expect(snapshotB, snapshotA);
  });

  test('merge failure keeps the cached position; a later round with the causality fixed applies and advances', () async {
    final v = await twoVaults(bOwnStreamId: dummyOwnStream);
    // A2's first transaction causally depends on A1#1, which has not been
    // published yet: valid segment, unmergeable transaction.
    final txA1 = buildTransactions(streamA1, 'page-1', 1).single;
    final txB1 = fieldTx(streamA2, 1, 'page-1', [ValueVersionId(txA1.txId, 0)], ChangeList.text('from B'), [txA1.txId], 1700000002000);
    await v.a.publishActive(streamA2, [txB1]);

    final round1 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.appliedTransactions, 0);
    expect(round1.streams.single.status, isNot(StreamSyncStatus.advanced));
    expect(v.trackerB.positionOf(streamA2), isNull, reason: 'position advances only with a successful merge');
    expect(v.stateB.transactions, isEmpty);

    // The missing causal parent arrives.
    await v.a.publishActive(streamA1, [txA1]);
    final round2 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round2.failures, isEmpty, reason: round2.failures.map((f) => f.toString()).join('; '));
    expect(round2.appliedTransactions, 2);
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 1);
    expect(v.trackerB.positionOf(streamA2)!.lastVerifiedSeq, 1);
  });

  test('active growth with an unmergeable suffix does not advance; retry after the fix advances', () async {
    final v = await twoVaults(bOwnStreamId: dummyOwnStream);
    final tx1 = SyncTransaction(
      streamId: streamA1,
      seq: 1,
      hlcKey: hlc(1700000001010).toKey(),
      parents: const [],
      changes: [CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n', content: ChangeList.text('v1'))],
    );
    final tx2 = fieldTx(streamA1, 2, 'page-1', [ValueVersionId(tx1.txId, 0)], ChangeList.text('v2'), [tx1.txId], 1700000001020);
    await v.a.publishActive(streamA1, [tx1, tx2]);
    final round1 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.appliedTransactions, 2);
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 2);

    // Grown active: seq 3 merges, seq 4 depends on an undelivered stream.
    final tx3 = fieldTx(streamA1, 3, 'page-1', [ValueVersionId(tx2.txId, 0)], ChangeList.text('v3'), [tx2.txId], 1700000001030);
    final txA2 = SyncTransaction(
      streamId: streamA2,
      seq: 1,
      hlcKey: hlc(1700000001100).toKey(),
      parents: const [],
      changes: [CreateBlockChange(blockId: 'page-2', type: 'page', parentId: null, orderKey: 'n', content: ChangeList.text('p2'))],
    );
    final tx4 = fieldTx(streamA1, 4, 'page-2', [ValueVersionId(txA2.txId, 0)], ChangeList.text('p2 v2'), [tx3.txId, txA2.txId], 1700000001040);
    await v.a.publishActive(streamA1, [tx1, tx2, tx3, tx4]);

    final round2 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round2.appliedTransactions, 1, reason: 'only seq 3 merges');
    expect(round2.failures, isNotEmpty);
    expect(round2.streams.single.status, isNot(StreamSyncStatus.advanced));
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 2, reason: 'growth must not advance on merge failure');
    expect(v.stateB.transactions.length, 3);

    // The dependency arrives; the SAME grown file is re-offered. streamA1
    // is processed before streamA2, so seq 4 remains pending this round;
    // the position stays put and the next round completes the retry —
    // still without any reset.
    await v.a.publishActive(streamA2, [txA2]);
    final round3 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round3.streams.firstWhere((summary) => summary.streamId == streamA1).status, isNot(StreamSyncStatus.advanced));
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 2);
    expect(v.stateB.transactions.length, 4, reason: "tx1-3 plus the newly delivered parent");
    expect(v.stateB.transactions.containsKey(tx4.txId.canonical), isFalse);

    final round4 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round4.failures, isEmpty, reason: round4.failures.map((f) => f.toString()).join('; '));
    expect(v.stateB.transactions.length, 5);
    expect(v.stateB.transactions.containsKey(tx4.txId.canonical), isTrue);
    expect(v.trackerB.positionOf(streamA1)!.lastVerifiedSeq, 4);
    expect(v.trackerB.positionOf(streamA2)!.lastVerifiedSeq, 1);
  });

  test('read-only user (no write permission) is rejected even when active', () async {
    final userBKeys = await crypto.generateEd25519KeyPair();
    final registries = await buildRegistries(
      extraUsers: [
        UserRecord(
          userId: userB,
          name: 'Readonly',
          publicKey: userBKeys.publicKeyBase64Url,
          historicalKeys: const [],
          permissions: const [],
          updatedAt: hlc(1700000000200),
          removedAt: null,
          signature: '',
        ),
      ],
    );
    final a = await createVault(temp, 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final b = await createVault(temp, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final regB = await loadRegistries(b);
    final pipeline = SyncPipeline(
      crypto: crypto,
      transport: FileSyncTransport(remoteSyncRoot: a.syncRoot),
      ownStreamId: streamA1,
      registries: regB,
    );
    final state = MergeState();
    final tracker = StreamPositionTracker();

    final foreign = ForeignJournalVault(a, (publicKeyBase64Url: userBKeys.publicKeyBase64Url, privateKeyBase64Url: userBKeys.privateKeyBase64Url));
    await foreign.publishActive(streamBX, buildTransactions(streamBX, 'page-x', 1));

    final round = await pipeline.runRound(state, tracker);
    expect(round.appliedTransactions, 0);
    expect(state.transactions, isEmpty);
    expect(round.streams.single.status, StreamSyncStatus.unauthorized);
    expect(round.failures.single.reason, contains('registries'));
  });

  test('two active files: conflict is reported, no winner is applied', () async {
    final v = await twoVaults();
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 1), segmentId: 'seg-0001');
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-2', 1), segmentId: 'seg-0002');

    final round = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round.appliedTransactions, 0);
    expect(v.stateB.transactions, isEmpty);
    expect(v.trackerB.positionOf(streamA1), isNull);
    expect(round.streams.single.status, StreamSyncStatus.gap);
    expect(round.failures.any((failure) => failure.reason.contains('active conflict')), isTrue);
  });

  test('drift warning is reported once per transaction across rounds', () async {
    final v = await twoVaults();
    final future = DateTime.now().millisecondsSinceEpoch + 10 * 60 * 1000;
    await v.a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 2, futureMs: future));

    final round1 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round1.driftWarnings, hasLength(1));
    final round2 = await v.bFromA.runRound(v.stateB, v.trackerB);
    expect(round2.driftWarnings, isEmpty, reason: 'the same transaction is never re-warned between rounds');
  });

  test('registry refresh per round: revoke wins, older revision never rolls back, missing users.json fails closed', () async {
    final registries = await buildRegistries();
    final a = await createVault(temp, 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final b = await createVault(temp, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final stateB = MergeState();
    final trackerB = StreamPositionTracker();
    final provider = FileSyncRegistriesProvider(localSyncRoot: b.syncRoot, ownerUserId: userA, trustedOwnerKey: b.ownerKeys.publicKeyBase64Url, crypto: crypto);
    final pipeline = SyncPipeline(
      crypto: crypto,
      transport: FileSyncTransport(remoteSyncRoot: a.syncRoot),
      ownStreamId: streamA2,
      registriesProvider: provider,
    );

    await a.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 2));
    final round1 = await pipeline.runRound(stateB, trackerB);
    expect(round1.appliedTransactions, 2, reason: round1.failures.map((f) => f.toString()).join('; '));

    // Newer verified revision revokes dev1: the next round refuses it.
    final revoked = await buildRegistries(
      includeDefaultDevices: false,
      revisionMs: 1700000000200,
      devices: [
        DeviceRecord(deviceId: dev1, name: 'Device 1', addedAt: hlc(1700000000000), updatedAt: hlc(1700000000150), removedAt: hlc(1700000000150), signature: ''),
        DeviceRecord(deviceId: dev2, name: 'Device 2', addedAt: hlc(1700000000001), updatedAt: hlc(1700000000001), removedAt: null, signature: ''),
      ],
    );
    await installRegistries(b, revoked.usersJson, revoked.deviceJsons);
    final round2 = await pipeline.runRound(stateB, trackerB);
    expect(round2.streams.single.status, StreamSyncStatus.unauthorized, reason: 'revocation must be picked up by the refresh');

    // An OLDER revision that still shows dev1 as active must not roll the
    // accepted (newer, revoked) registries back (§7).
    final older = await buildRegistries(revisionMs: 1700000000050);
    await installRegistries(b, older.usersJson, older.deviceJsons);
    final round3 = await pipeline.runRound(stateB, trackerB);
    expect(round3.streams.single.status, StreamSyncStatus.unauthorized, reason: 'an older revision never replaces accepted newer authorization');

    // users.json gone: fail closed, local state untouched.
    await File(p.join(b.syncRoot, 'users.json')).delete();
    final round4 = await pipeline.runRound(stateB, trackerB);
    expect(round4.appliedTransactions, 0);
    expect(round4.failures.any((failure) => failure.reason.contains('fails closed')), isTrue);
    expect(stateB.transactions.length, 2, reason: 'local data is preserved');
  });

  test('an unavailable causal parent stays pending without aborting other streams', () async {
    final registries = await buildRegistries();
    final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    await vault.publishActive(streamA1, buildTransactions(streamA1, 'page-a', 1));

    final remote = TxFactory(userA, dev2);
    final missingParent = TransactionId(streamBX, 1);
    final pending = remote.build((c) => c.create('page-b', 'page'), alsoParents: [missingParent]);
    await vault.publishActive(streamA2, [pending]);

    final pipeline = SyncPipeline(
      crypto: crypto,
      transport: FileSyncTransport(remoteSyncRoot: vault.syncRoot),
      ownStreamId: streamBX,
      registries: await loadRegistries(vault),
      historyResolver: (state, pending) => throw StateError('parent stream is not delivered'),
    );
    final result = await pipeline.runRound(MergeState(), StreamPositionTracker());
    expect(result, isNotNull);
    expect(result.failures.map((failure) => failure.reason).join('\n'), contains('causal history unavailable'));
    expect(result.streams.where((summary) => summary.streamId == streamA1).single.lastVerifiedSeq, 1);
    expect(result.streams.where((summary) => summary.streamId == streamA2).single.lastVerifiedSeq, 0);
  });
}

/// Publishes exact bytes for the active file (used by the growth tests).
final class IoSegmentPublisherForTest {
  static Future<void> publish(TestJournalVault vault, StreamId stream, String segmentId, List<int> bytes) async {
    await vault.writeFile(p.join(vault.streamDir(stream), activeSegmentFileName(segmentId)), bytes);
  }
}

/// A transport wrapper that records every segment byte fetch, to prove which
/// files a sync round actually reads.
final class _CountingTransport implements SyncTransport {
  _CountingTransport(this._inner);

  final SyncTransport _inner;
  final List<String> fetches = [];

  @override
  Future<SyncDiscoveryResult> discoverStreams() => _inner.discoverStreams();

  @override
  Future<List<int>?> fetchSegmentBytes(StreamId stream, String fileName) async {
    fetches.add('${stream.canonical}/$fileName');
    return _inner.fetchSegmentBytes(stream, fileName);
  }

  @override
  Future<Stream<List<int>>?> openBlob(String hash) => _inner.openBlob(hash);
}
