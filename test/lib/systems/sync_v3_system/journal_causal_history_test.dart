// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/journal_causal_history.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/merge_state_codec.dart';
import 'package:noetec/systems/sync_v3_system/sync_authorization.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

import 'sync_v3_harness.dart';

Future<void> _writeSegment(Directory temp, StreamId stream, String privateKey, ICryptoService crypto, List<SyncTransaction> txs) async {
  final writer = SegmentOwnerWriter(streamId: stream, segmentId: 'seg-0001', privateKeyBase64Url: privateKey, crypto: crypto);
  var bytes = <int>[];
  for (final tx in txs) {
    bytes = await writer.append(tx);
  }
  final file = File(p.join(temp.path, '.sync', syncStreamsDirName, stream.canonical, 'seg-0001.active.jsonl'));
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

class _TestRegistriesProvider implements SyncRegistriesProvider {
  _TestRegistriesProvider(this.registries);
  final VerifiedRegistries registries;

  @override
  Future<VerifiedRegistries?> currentRegistries() async => registries;
}

VerifiedRegistries _registriesFor(Map<StreamId, String> publicKeysByStream) {
  final alice = publicKeysByStream.keys.first;
  const hlc = Hlc(physicalMs: 1, counter: 0, deviceId: 'a1b2c3d4');
  return VerifiedRegistries(
    ownerUserId: alice.userId,
    trustedOwnerKey: publicKeysByStream.values.first,
    userRegistry: UserRegistry(
      version: 2,
      revision: hlc,
      parent: null,
      ownerUserId: alice.userId,
      users: [
        for (final entry in publicKeysByStream.entries)
          UserRecord(userId: entry.key.userId, name: 'user', publicKey: entry.value, permissions: const ['write'], updatedAt: hlc, removedAt: null, signature: 'sig'),
      ],
      signature: 'sig',
    ),
    deviceRegistries: {
      for (final entry in publicKeysByStream.entries)
        entry.key.userId: DeviceRegistry(
          version: 2,
          revision: hlc,
          parent: null,
          userId: entry.key.userId,
          devices: [DeviceRecord(deviceId: entry.key.deviceId, name: 'device', addedAt: hlc, updatedAt: hlc, removedAt: null, signature: 'sig')],
          signature: 'sig',
        ),
    },
  );
}

void main() {
  test('a late edit loads only its own journal segment and required metadata', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-history-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 19));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final stream = alice.streamId;
      final engine = MergeEngine();
      final live = MergeState();
      final created = alice.build((c) {
        c.create('page-1', 'page');
        c.create('b1', 'paragraph', parent: 'page-1', content: ChangeList.text('v1'));
      });
      final edit2 = alice.build((c) => c.field('b1', 'content', base: [ValueVersionId(created.txId, 1)], value: ChangeList.text('v2')));
      final edit3 = alice.build((c) => c.field('b1', 'content', base: [ValueVersionId(edit2.txId, 0)], value: ChangeList.text('v3')));
      for (final tx in [created, edit2, edit3]) {
        expect(engine.apply(live, tx).status, ApplyStatus.applied);
      }

      final syncRoot = p.join(temp.path, '.sync');
      final writer = SegmentOwnerWriter(streamId: stream, segmentId: 'seg-0001', privateKeyBase64Url: keys.privateKeyBase64Url, crypto: crypto);
      var bytes = <int>[];
      for (final tx in [created, edit2, edit3]) {
        bytes = await writer.append(tx);
      }
      final file = File(p.join(syncRoot, syncStreamsDirName, stream.canonical, 'seg-0001.active.jsonl'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);

      final restored = const MergeStateCodec().decode(const MergeStateCodec().encode(live));
      final history = JournalCausalHistory(syncRoot: syncRoot, ownStreamId: stream, ownPublicKey: keys.publicKeyBase64Url, crypto: crypto);

      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final lateBranch = bob.build(
        (c) => c.field('b1', 'content', base: [ValueVersionId(created.txId, 1)], value: ChangeList.text('late-branch')),
        alsoParents: [created.txId],
      );
      for (var attempt = 0; attempt < 8; attempt++) {
        final result = engine.apply(restored, lateBranch);
        if (result.status != ApplyStatus.pending) {
          expect(result.status, ApplyStatus.applied);
          break;
        }
        await history.ensure(restored, result);
        if (attempt == 7) fail('causal hydration did not finish');
      }

      expect(history.segmentsRead, 1, reason: 'all required records came from the one matching signed segment');
      expect(restored.transactions.length, 2, reason: 'only the created parent and the late branch are needed');
      expect(restored.block('b1').content.headKeys, hasLength(2), reason: 'the late branch becomes a conflict, not a replayed history');
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('missing causal parent with CreateBlockChange is applied, not just summarized, and re-delivery is idempotent', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-create-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 21));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final engine = MergeEngine();

      final created = alice.build((c) {
        c.create('page-1', 'page');
        c.create('b1', 'paragraph', parent: 'page-1', content: ChangeList.text('v1'));
      });
      final child = bob.build(
        (c) => c.create('b2', 'paragraph', parent: 'b1', content: ChangeList.text('from bob')),
        alsoParents: [created.txId],
      );
      await _writeSegment(temp, alice.streamId, keys.privateKeyBase64Url, crypto, [created]);

      final state = MergeState();
      final pending = engine.apply(state, child);
      expect(pending.status, ApplyStatus.pending);
      expect(pending.missingTransactions, [created.txId]);

      final history = JournalCausalHistory(syncRoot: p.join(temp.path, '.sync'), ownStreamId: alice.streamId, ownPublicKey: keys.publicKeyBase64Url, crypto: crypto);
      await history.ensure(state, pending);

      expect(state.blocks['page-1'], isNotNull);
      expect(state.blocks['b1'], isNotNull, reason: 'the parent CreateBlockChange must really materialize the block');
      expect(engine.apply(state, child).status, ApplyStatus.applied);

      final cold = MergeState();
      expect(engine.apply(cold, created).status, ApplyStatus.applied);
      expect(engine.apply(cold, child).status, ApplyStatus.applied);
      expect(state.canonicalSnapshot(), cold.canonicalSnapshot());

      final before = state.canonicalSnapshot();
      expect(engine.apply(state, child).status, ApplyStatus.alreadyApplied);
      await history.ensure(state, pending);
      expect(state.canonicalSnapshot(), before);
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('multi-level cross-stream causal chain hydrates missing own-stream predecessors in order', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-chain-');
    final crypto = CryptoServiceImpl();
    try {
      final aliceKeys = await crypto.deriveIdentityKeyPair(List.filled(32, 22));
      final bobKeys = await crypto.deriveIdentityKeyPair(List.filled(32, 23));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-3333-4000-8000-000000000003');
      final engine = MergeEngine();

      final a1 = alice.build((c) {
        c.create('page-1', 'page');
        c.create('b1', 'paragraph', parent: 'page-1', content: ChangeList.text('v1'));
      });
      final a2 = alice.build((c) => c.field('b1', 'content', base: [ValueVersionId(a1.txId, 1)], value: ChangeList.text('v2')));
      final b1 = bob.build(
        (c) => c.create('b2', 'paragraph', parent: 'page-1', content: ChangeList.text('b2-v0')),
        alsoParents: [a1.txId],
      );
      final b2 = bob.build(
        (c) => c.field('b2', 'content', base: [ValueVersionId(b1.txId, 0)], value: ChangeList.text('b2-v1')),
        alsoParents: [a2.txId],
      );
      final c1 = carol.build((c) => c.create('c1', 'paragraph', parent: 'b2'), alsoParents: [b2.txId]);

      await _writeSegment(temp, alice.streamId, aliceKeys.privateKeyBase64Url, crypto, [a1, a2]);
      await _writeSegment(temp, bob.streamId, bobKeys.privateKeyBase64Url, crypto, [b1, b2]);

      final state = MergeState();
      final pending = engine.apply(state, c1);
      expect(pending.status, ApplyStatus.pending);
      expect(pending.missingTransactions, [b2.txId]);

      final history = JournalCausalHistory(
        syncRoot: p.join(temp.path, '.sync'),
        ownStreamId: carol.streamId,
        ownPublicKey: 'unused',
        crypto: crypto,
        registries: _TestRegistriesProvider(_registriesFor({alice.streamId: aliceKeys.publicKeyBase64Url, bob.streamId: bobKeys.publicKeyBase64Url})),
      );
      await history.ensure(state, pending);
      expect(engine.apply(state, c1).status, ApplyStatus.applied);

      final cold = MergeState();
      for (final tx in [a1, a2, b1, b2, c1]) {
        expect(engine.apply(cold, tx).status, ApplyStatus.applied);
      }
      expect(state.canonicalSnapshot(), cold.canonicalSnapshot());
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('self-parent and cross-stream parent cycles fail without hanging or faking applied summaries', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-cycle-');
    final crypto = CryptoServiceImpl();
    try {
      final aliceKeys = await crypto.deriveIdentityKeyPair(List.filled(32, 24));
      final bobKeys = await crypto.deriveIdentityKeyPair(List.filled(32, 25));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final engine = MergeEngine();

      final selfParent = SyncTransaction(
        streamId: alice.streamId,
        seq: 1,
        hlcKey: '1000-0000-a1b2c3d4',
        parents: [TransactionId(alice.streamId, 1)],
        changes: [CreateBlockChange(blockId: 'self-block', type: 'paragraph', orderKey: 'n')],
      );
      final dependent = bob.build((c) => c.create('b1', 'paragraph'), alsoParents: [selfParent.txId]);
      await _writeSegment(temp, alice.streamId, aliceKeys.privateKeyBase64Url, crypto, [selfParent]);

      final history = JournalCausalHistory(syncRoot: p.join(temp.path, '.sync'), ownStreamId: alice.streamId, ownPublicKey: aliceKeys.publicKeyBase64Url, crypto: crypto);
      final state = MergeState();
      final pending = engine.apply(state, dependent);
      expect(pending.status, ApplyStatus.pending);

      await expectLater(history.ensure(state, pending), throwsA(isA<StateError>()));
      expect(state.transactions, isEmpty);
      expect(state.blocks, isEmpty);

      final aBase = SyncTransaction(
        streamId: alice.streamId,
        seq: 1,
        hlcKey: '1000-0000-a1b2c3d4',
        changes: [CreateBlockChange(blockId: 'a1', type: 'paragraph', orderKey: 'n')],
      );
      final aCycle = SyncTransaction(
        streamId: alice.streamId,
        seq: 2,
        hlcKey: '1001-0000-a1b2c3d4',
        parents: [TransactionId(alice.streamId, 1), TransactionId(bob.streamId, 1)],
        changes: [CreateBlockChange(blockId: 'a2', type: 'paragraph', orderKey: 'n')],
      );
      final bCycle = SyncTransaction(
        streamId: bob.streamId,
        seq: 1,
        hlcKey: '1000-0001-a1b2c3d4',
        parents: [TransactionId(alice.streamId, 2)],
        changes: [CreateBlockChange(blockId: 'b0', type: 'paragraph', orderKey: 'n')],
      );
      final c1 = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-3333-4000-8000-000000000003').build((c) => c.create('c0', 'paragraph'), alsoParents: [aCycle.txId]);
      await _writeSegment(temp, bob.streamId, bobKeys.privateKeyBase64Url, crypto, [bCycle]);
      await _writeSegment(temp, alice.streamId, aliceKeys.privateKeyBase64Url, crypto, [aBase, aCycle]);

      final cycleState = MergeState();
      final cyclePending = engine.apply(cycleState, c1);
      expect(cyclePending.status, ApplyStatus.pending);
      final cycleHistory = JournalCausalHistory(
        syncRoot: p.join(temp.path, '.sync'),
        ownStreamId: alice.streamId,
        ownPublicKey: aliceKeys.publicKeyBase64Url,
        crypto: crypto,
        registries: _TestRegistriesProvider(_registriesFor({alice.streamId: aliceKeys.publicKeyBase64Url, bob.streamId: bobKeys.publicKeyBase64Url})),
      );
      await expectLater(cycleHistory.ensure(cycleState, cyclePending), throwsA(isA<StateError>()));
      expect(cycleState.transactions, isEmpty);
      expect(cycleState.blocks, isEmpty);
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('a failed hydration rolls back earlier staged transactions without leaving partial state', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-rollback-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 26));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final engine = MergeEngine();

      final good = alice.build((c) => c.create('b1', 'paragraph', content: ChangeList.text('ok')));
      final bad = SyncTransaction(
        streamId: alice.streamId,
        seq: 2,
        hlcKey: '2000-0000-a1b2c3d4',
        changes: [CreateBlockChange(blockId: 'b2', type: 'paragraph', orderKey: 'n')],
      );
      final dependent = bob.build((c) => c.create('b3', 'paragraph'), alsoParents: [bad.txId]);
      await _writeSegment(temp, alice.streamId, keys.privateKeyBase64Url, crypto, [good, bad]);

      final state = MergeState();
      final pending = engine.apply(state, dependent);
      expect(pending.status, ApplyStatus.pending);
      expect(pending.missingTransactions, [bad.txId]);

      final history = JournalCausalHistory(syncRoot: p.join(temp.path, '.sync'), ownStreamId: alice.streamId, ownPublicKey: keys.publicKeyBase64Url, crypto: crypto);
      await expectLater(history.ensure(state, pending), throwsA(isA<StateError>()));
      expect(state.transactions, isEmpty, reason: 'the staged predecessor summary must roll back when a later dependency fails');
      expect(state.blocks, isEmpty, reason: 'the staged predecessor block must roll back too');

      final missingGrandparent = SyncTransaction(
        streamId: alice.streamId,
        seq: 3,
        hlcKey: '3000-0000-a1b2c3d4',
        parents: [TransactionId(alice.streamId, 2), TransactionId(bob.streamId, 99)],
        changes: [CreateBlockChange(blockId: 'b4', type: 'paragraph', orderKey: 'n')],
      );
      final missingDep = TxFactory(
        'cccccccc-0000-4000-8000-000000000003',
        '00000000-3333-4000-8000-000000000003',
      ).build((c) => c.create('c1', 'paragraph'), alsoParents: [missingGrandparent.txId]);
      await _writeSegment(temp, alice.streamId, keys.privateKeyBase64Url, crypto, [good, bad, missingGrandparent]);
      await expectLater(history.ensure(state, engine.apply(state, missingDep)), throwsA(isA<StateError>()));
      expect(state.transactions, isEmpty);
      expect(state.blocks, isEmpty);
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('a missing version backed by a non-field journal change fails fast with StateError and no partial state', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-no-progress-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 27));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final engine = MergeEngine();

      final created = alice.build((c) {
        c.create('b1', 'paragraph', content: ChangeList.text('v1'));
        c.create('b2', 'paragraph');
      });
      final deleted = alice.build((c) => c.delete('b1', base: [ValueVersionId(created.txId, 0)]));
      final dependent = bob.build(
        (c) => c.placement('b2', parent: null, order: 'z', base: [ValueVersionId(deleted.txId, 0)]),
        alsoParents: [deleted.txId],
      );
      final grandchild = bob.build((c) => c.create('b3', 'paragraph'), alsoParents: [dependent.txId]);
      await _writeSegment(temp, alice.streamId, keys.privateKeyBase64Url, crypto, [created, deleted]);
      await _writeSegment(temp, bob.streamId, keys.privateKeyBase64Url, crypto, [dependent, grandchild]);

      final history = JournalCausalHistory(
        syncRoot: p.join(temp.path, '.sync'),
        ownStreamId: alice.streamId,
        ownPublicKey: keys.publicKeyBase64Url,
        crypto: crypto,
        registries: _TestRegistriesProvider(_registriesFor({alice.streamId: keys.publicKeyBase64Url, bob.streamId: keys.publicKeyBase64Url})),
      );
      final state = MergeState();
      final pending = engine.apply(state, grandchild);
      expect(pending.status, ApplyStatus.pending);
      expect(pending.missingTransactions, [dependent.txId]);

      await expectLater(history.ensure(state, pending).timeout(const Duration(seconds: 3)), throwsA(isA<StateError>()));
      expect(state.transactions, isEmpty);
      expect(state.blocks, isEmpty);

      final direct = ApplyResult(ApplyStatus.pending, 'unknown base', const [], [(blockId: 'b2', field: 'placement', version: ValueVersionId(deleted.txId, 0))]);
      await expectLater(history.ensure(state, direct).timeout(const Duration(seconds: 3)), throwsA(isA<StateError>()));
      expect(state.transactions, isEmpty);
      expect(state.blocks, isEmpty);
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('a failed hydration on a non-empty warm state preserves blocks, summaries, heads, and placement-edge cache', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-warm-rollback-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 28));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final engine = MergeEngine();

      final created = alice.build((c) {
        c.create('p', 'page');
        c.create('x', 'paragraph', parent: 'p', order: 'a', content: ChangeList.text('x0'));
        c.create('y', 'paragraph', parent: 'p', order: 'b');
      });
      final deleted = alice.build((c) => c.delete('y', base: [ValueVersionId(created.txId, 2)]));
      final badDependent = bob.build(
        (c) => c.field('x', 'content', base: [ValueVersionId(deleted.txId, 0)], value: ChangeList.text('bad')),
        alsoParents: [deleted.txId],
      );
      await _writeSegment(temp, alice.streamId, keys.privateKeyBase64Url, crypto, [created, deleted]);
      await _writeSegment(temp, bob.streamId, keys.privateKeyBase64Url, crypto, [badDependent]);

      final live = MergeState();
      expect(engine.apply(live, created).status, ApplyStatus.applied);
      final warm = const MergeStateCodec().decode(const MergeStateCodec().encode(live));
      final history = JournalCausalHistory(
        syncRoot: p.join(temp.path, '.sync'),
        ownStreamId: alice.streamId,
        ownPublicKey: keys.publicKeyBase64Url,
        crypto: crypto,
        registries: _TestRegistriesProvider(_registriesFor({alice.streamId: keys.publicKeyBase64Url, bob.streamId: keys.publicKeyBase64Url})),
      );
      await history.ensure(warm, ApplyResult(ApplyStatus.pending, 'missing', [created.txId]));
      expect(warm.transactions.keys, [created.txId.canonical]);

      warm.ensurePlacementEdges();
      final rebuilds = warm.debugPlacementEdgeRebuildCount;
      final snapshotBefore = writeStrictJsonString(warm.canonicalSnapshot());
      final xBlock = warm.block('x');
      final pBlock = warm.block('p');
      final yBlock = warm.block('y');

      final pending = engine.apply(warm, badDependent);
      expect(pending.status, ApplyStatus.pending);
      expect(pending.missingTransactions, [deleted.txId]);
      final batched = ApplyResult(ApplyStatus.pending, 'missing', [deleted.txId, badDependent.txId]);
      await expectLater(history.ensure(warm, batched).timeout(const Duration(seconds: 3)), throwsA(isA<StateError>()));

      expect(writeStrictJsonString(warm.canonicalSnapshot()), snapshotBefore);
      expect(warm.transactions.keys, [created.txId.canonical]);
      expect(identical(warm.block('x'), xBlock), isTrue);
      expect(identical(warm.block('p'), pBlock), isTrue);
      expect(identical(warm.block('y'), yBlock), isTrue);
      expect(warm.streamHeads, live.streamHeads);
      warm.ensurePlacementEdges();
      expect(warm.debugPlacementEdgeRebuildCount, rebuilds, reason: 'the live placement-edge cache must not be invalidated by a rolled-back hydration');
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('warm-frontier hydration rejects a compact state missing a block touched by the transaction', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-missing-blocks-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 29));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final created = alice.build((c) {
        c.create('b1', 'paragraph');
        c.create('b2', 'paragraph');
      });
      await _writeSegment(temp, alice.streamId, keys.privateKeyBase64Url, crypto, [created]);
      final history = JournalCausalHistory(syncRoot: p.join(temp.path, '.sync'), ownStreamId: alice.streamId, ownPublicKey: keys.publicKeyBase64Url, crypto: crypto);

      final emptyAtFrontier = MergeState()..restoreStreamHead(alice.streamId, 5);
      final pending = ApplyResult(ApplyStatus.pending, 'missing', [created.txId]);
      await expectLater(history.ensure(emptyAtFrontier, pending), throwsA(isA<StateError>()));
      expect(emptyAtFrontier.transactions, isEmpty);
      expect(emptyAtFrontier.blocks, isEmpty);

      final full = MergeState();
      expect(MergeEngine().apply(full, created).status, ApplyStatus.applied);
      final rows = const MergeStateCodec().encodeRows(full);
      final partial = const MergeStateCodec().decodeRows(
        MergeStateCacheRows(schemasJson: rows.schemasJson, identityConflictsJson: rows.identityConflictsJson, blocks: {'b1': rows.blocks['b1']!}, streamHeads: rows.streamHeads),
      );
      final before = writeStrictJsonString(partial.canonicalSnapshot());
      await expectLater(history.ensure(partial, pending), throwsA(isA<StateError>()));
      expect(writeStrictJsonString(partial.canonicalSnapshot()), before);
      expect(partial.transactions, isEmpty);
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('custom LWW property policy during hydration matches the cold canonical snapshot', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-lww-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 30));
      final registry = BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.lww)],
      );
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final engine = MergeEngine();

      final created = alice.build((c) => c.create('b1', 'paragraph', props: const {'status': 'todo'}));
      final edit = alice.build((c) => c.field('b1', 'props.status', base: [ValueVersionId(created.txId, 0)], value: 'doing', policy: 'lww'), hlcMs: 2000);
      final lateBranch = bob.build(
        (c) => c.field('b1', 'props.status', base: [ValueVersionId(created.txId, 0)], value: 'late', policy: 'lww'),
        alsoParents: [created.txId, edit.txId],
        hlcMs: 3000,
      );
      await _writeSegment(temp, alice.streamId, keys.privateKeyBase64Url, crypto, [created, edit]);

      final cold = MergeState(schemas: registry);
      for (final tx in [created, edit, lateBranch]) {
        expect(engine.apply(cold, tx).status, ApplyStatus.applied);
      }
      final coldSnapshot = writeStrictJsonString(cold.canonicalSnapshot());

      final live = MergeState(schemas: registry);
      expect(engine.apply(live, created).status, ApplyStatus.applied);
      expect(engine.apply(live, edit).status, ApplyStatus.applied);
      final warm = const MergeStateCodec().decode(const MergeStateCodec().encode(live));
      final history = JournalCausalHistory(syncRoot: p.join(temp.path, '.sync'), ownStreamId: alice.streamId, ownPublicKey: keys.publicKeyBase64Url, crypto: crypto);

      for (var attempt = 0; attempt < 8; attempt++) {
        final result = engine.apply(warm, lateBranch);
        if (result.status != ApplyStatus.pending) {
          expect(result.status, ApplyStatus.applied, reason: result.reason);
          break;
        }
        await history.ensure(warm, result);
        if (attempt == 7) fail('causal hydration did not finish');
      }
      expect(writeStrictJsonString(warm.canonicalSnapshot()), coldSnapshot);
      expect(warm.block('b1').props['status']!.historical[ValueVersionId(created.txId, 0).canonical]!.policy, FieldMergePolicy.lww);

      final fresh = MergeState(schemas: registry);
      for (var attempt = 0; attempt < 8; attempt++) {
        final result = engine.apply(fresh, lateBranch);
        if (result.status != ApplyStatus.pending) {
          expect(result.status, ApplyStatus.applied, reason: result.reason);
          break;
        }
        await history.ensure(fresh, result);
        if (attempt == 7) fail('causal hydration did not finish');
      }
      expect(writeStrictJsonString(fresh.canonicalSnapshot()), coldSnapshot);
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });
}
