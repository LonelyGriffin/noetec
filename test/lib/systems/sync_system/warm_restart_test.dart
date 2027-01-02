// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Warm-restart regressions on the real production harness: the compact
// merge-state cache in `.noetec/cache/index.sqlite` must turn a restart into
// an INCREMENTAL catch-up — old sealed segments below a cached head are
// never read (proven by a counting segment-file loader), the cached head
// and the tail are verified through the single VerifiedStreamReader, and
// the restored state is byte-identical to the cold full replay. Every
// inconsistency (corrupt cache, schema mismatch, missing head bytes,
// partial delivery below the frontier) must fail closed to the full
// materialization with writer state and unsaved branches untouched;
// crash-after-journal and torn-active recovery must keep working with a
// warm cache present.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/index_system/index_store.dart';
import 'package:noetec/systems/stream_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_system/merge_engine.dart';
import 'package:noetec/systems/sync_system/merge_state.dart';
import 'package:noetec/systems/sync_system/merge_state_codec.dart';
import 'package:noetec/systems/sync_system/outbox_segment_publisher.dart';
import 'package:noetec/systems/sync_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_system/sync_discovery.dart';
import 'package:noetec/systems/sync_system/sync_transport.dart';
import 'package:noetec/systems/sync_system/vault_runtime_adapter.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../../../helpers/journal_test_vault.dart' show buildRegistries, createVault, dev1, dev2, userA;
import '../../../helpers/vault_runtime_harness.dart';

/// Counts every segment file the sync runtime reads from the local mirror,
/// so a test can prove which files a bind did NOT read.
final class CountingLoader {
  final List<String> reads = [];

  Future<List<int>> call(String path) async {
    reads.add(path);
    return File(path).readAsBytes();
  }

  bool get readAnySealed => reads.any((path) => path.endsWith('.sealed.jsonl'));
}

/// A [SegmentPublisher] that passes through until [close]d, then blocks every
/// publication until [release] — pinning a save inside its §12 journal stage.
final class GatedPublisher implements SegmentPublisher {
  GatedPublisher(this._inner);

  final SegmentPublisher _inner;
  Completer<void>? _gate;

  /// Every publishAtomic call observed (including the blocked one).
  final List<String> published = [];

  void close() => _gate ??= Completer<void>();

  void release() => _gate?.complete();

  @override
  Future<void> publishAtomic(String path, List<int> bytes) async {
    published.add(path);
    final gate = _gate;
    if (gate != null) {
      await gate.future;
    }
    return _inner.publishAtomic(path, bytes);
  }
}

/// A [SyncTransport] that delays every segment fetch — keeping a round
/// in flight while the test delivers more bytes.
final class SlowTransport implements SyncTransport {
  SlowTransport(this._inner, {this.delay = const Duration(milliseconds: 800)});

  final SyncTransport _inner;
  final Duration delay;

  @override
  Future<SyncDiscoveryResult> discoverStreams() => _inner.discoverStreams();

  @override
  Future<List<int>?> fetchSegmentBytes(StreamId stream, String fileName) async {
    // Read first, then stall: the in-flight round keeps the bytes it
    // discovered, and a delivery that lands during the stall is merged by
    // the FOLLOW-UP pass, not by accident of rereading the same fetch.
    final bytes = await _inner.fetchSegmentBytes(stream, fileName);
    await Future<void>.delayed(delay);
    return bytes;
  }

  @override
  Future<Stream<List<int>>?> openBlob(String hash) => _inner.openBlob(hash);
}

/// Every cached stream position must be at or below the contiguously
/// materialized history of merge-state: positions newer than state are the
/// warm-restart hazard the mutation queue exists to prevent.
Future<void> _expectPositionsNeverNewerThanState(RuntimeTestDevice dev) async {
  final byStream = <String, List<int>>{};
  for (final tx in dev.sync.mergeState.transactions.values) {
    byStream.putIfAbsent(tx.streamId.canonical, () => []).add(tx.seq);
  }

  int floor(List<int> seqs) {
    if (seqs.isEmpty) return 0;
    final sorted = [...seqs]..sort();
    var result = 0;
    for (final seq in sorted) {
      if (seq == result + 1) {
        result = seq;
      } else if (seq > result + 1) {
        break;
      }
    }
    return result;
  }

  final positions = await dev.index.positions();
  for (final row in positions) {
    expect(
      floor(byStream[row.streamId] ?? const []),
      greaterThanOrEqualTo(row.lastVerifiedSeq),
      reason: 'cached position is newer than the materialized state for ${row.streamId}',
    );
  }
}

Object? _contentHeadValue(MergeState state, String blockId) {
  final family = state.block(blockId).content;
  if (family.headKeys.length != 1) return null;
  return family.versions[family.headKeys.first]?.value;
}

void main() {
  late Directory tempDir;
  RuntimeTestDevice? deviceA;
  RuntimeTestDevice? deviceB;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-warm-restart-');
  });

  tearDown(() async {
    await deviceA?.dispose();
    await deviceB?.dispose();
    deviceA = null;
    deviceB = null;
    await tempDir.delete(recursive: true);
  });

  group('warm restart —', () {
    test('own stream: sealed history below the cached head is NOT read; materialized state is identical', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      // First bind: welcome + two edits live in the active segment.
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      await saveContentEdit(a, blockId, 'warm-v2');
      await saveContentEdit(a, blockId, 'warm-v3');

      // Rebind with a rotation threshold at the current covered size: the
      // next save seals seg-0001 [1..3] and continues in seg-0002, so the
      // own stream has sealed history below its active head.
      final covered = a.sync.writerState!.ownHead.activeCoveredBytes;
      await a.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        activeSegmentRotationThreshold: covered,
      );
      final rotated = deviceA!;
      await saveContentEdit(rotated, blockId, 'warm-v4');
      final ownDir = Directory(p.join(rotated.syncRootPath, 'streams', rotated.streamId.canonical));
      final sealed = ownDir.listSync().whereType<File>().where((f) => f.path.endsWith('.sealed.jsonl')).toList();
      expect(sealed, hasLength(1), reason: 'seg-0001 is sealed below the active head');

      final before = mergeStateFingerprint(rotated.sync.mergeState);

      // Restart with a counting loader. The cached head position still
      // names the PRE-rotation active segment, so this bind verifies that
      // segment's delivered sealed twin (a legal finalization check) plus
      // the active continuation — and refreshes the cached position.
      final first = CountingLoader();
      await rotated.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        activeSegmentRotationThreshold: covered,
        segmentFileBytesLoader: first.call,
      );
      final caughtUp = deviceA!;
      expect(caughtUp.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${caughtUp.sync.recoveryError.value}');
      expect(caughtUp.sync.historyCoverageGap.value, isEmpty);
      expect(mergeStateFingerprint(caughtUp.sync.mergeState), before, reason: 'the restored compact state is exactly the pre-restart state');
      expect(first.reads.any((path) => path.endsWith('seg-0002.active.jsonl')), isTrue, reason: 'the active head must be verified: ${first.reads}');

      // The SECOND warm restart is the steady state: the cached head now
      // names seg-0002, so the sealed history below it is never read. An
      // unchanged cache must not be fully rewritten on this path.
      final savedAtBeforeSteadyRestart = _cacheSavedAtMs(vaultA.root.path);
      final loader = CountingLoader();
      await caughtUp.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        activeSegmentRotationThreshold: covered,
        segmentFileBytesLoader: loader.call,
      );
      final restarted = deviceA!;

      expect(restarted.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${restarted.sync.recoveryError.value}');
      expect(restarted.sync.historyCoverageGap.value, isEmpty);
      expect(loader.readAnySealed, isFalse, reason: 'sealed history below the cached head must never be read: ${loader.reads}');
      expect(loader.reads, isNotEmpty, reason: 'the cached head (active) file must be verified');
      expect(mergeStateFingerprint(restarted.sync.mergeState), before, reason: 'the restored compact state is exactly the pre-restart state');
      expect(_cacheSavedAtMs(vaultA.root.path), savedAtBeforeSteadyRestart, reason: 'a cache hit with no caught-up transactions must not trigger a full cache rewrite');
      // And the merge continues: a late save works and lands on the
      // restored state.
      await saveContentEdit(restarted, blockId, 'warm-v5');
      expect(_contentHeadValue(restarted.sync.mergeState, blockId).toString(), contains('warm-v5'));
    });

    test('remote stream: a peer device restarts warm, reads only the head and the tail, and converges', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      await saveContentEdit(a, blockId, 'remote-v2');
      await saveContentEdit(a, blockId, 'remote-v3');

      // Seal seg-0001 [1..3] on A, then two more edits in seg-0002 [4..6].
      final covered = a.sync.writerState!.ownHead.activeCoveredBytes;
      await a.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        activeSegmentRotationThreshold: covered,
      );
      final rotated = deviceA!;
      await saveContentEdit(rotated, blockId, 'remote-v4');
      await saveContentEdit(rotated, blockId, 'remote-v5');
      final aPrint = mergeStateFingerprint(rotated.sync.mergeState);

      // A's growth phase runs under the default (huge) rotation threshold:
      // the head segment grows in place instead of sealing again.
      await rotated.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final steadyA = deviceA!;

      // B joins cold (full replay of the delivered mirror), then syncs so
      // its index caches A's stream position.
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'dev2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final b = deviceB!;
      expect(mergeStateFingerprint(b.sync.mergeState), aPrint, reason: 'cold full replay converges');
      // Let the post-bind sync round persist B's cached position for A's
      // stream before the restart.
      await runIdleSyncRound(b);

      // B restarts warm: A's sealed seg-0001 below the cached head is never
      // read; the cached head file is.
      final loader = CountingLoader();
      await b.dispose();
      deviceB = null;
      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'dev2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
        segmentFileBytesLoader: loader.call,
      );
      final warmB = deviceB!;
      expect(warmB.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${warmB.sync.recoveryError.value}');
      expect(warmB.sync.historyCoverageGap.value, isEmpty);
      expect(loader.readAnySealed, isFalse, reason: 'A\'s sealed history below the cached head must never be read: ${loader.reads}');
      expect(loader.reads.any((path) => path.contains(steadyA.streamId.canonical) && path.endsWith('.active.jsonl')), isTrue);
      expect(mergeStateFingerprint(warmB.sync.mergeState), aPrint);

      // A grows the head segment [4..5] -> [4..7]; the bytes reach B's
      // mirror through the ordinary delivery.
      await saveContentEdit(steadyA, blockId, 'remote-v6');
      await saveContentEdit(steadyA, blockId, 'remote-v7');
      final grownPrint = mergeStateFingerprint(steadyA.sync.mergeState);
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      await warmB.index.watcher!.scanNow();
      await waitForCondition(() => mergeStateFingerprint(warmB.sync.mergeState) == grownPrint, what: 'B to merge the grown tail');
      await runIdleSyncRound(warmB);

      // B restarts warm again: the delivered head is ABOVE the cached
      // frontier, so the bind itself applies the tail incrementally — no
      // full replay, sealed history still unread.
      final second = CountingLoader();
      await warmB.dispose();
      deviceB = null;
      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'dev2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
        segmentFileBytesLoader: second.call,
      );
      final caughtUp = deviceB!;
      expect(caughtUp.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${caughtUp.sync.recoveryError.value}');
      expect(caughtUp.sync.historyCoverageGap.value, isEmpty);
      expect(second.readAnySealed, isFalse, reason: 'sealed history still unread while the grown head is verified: ${second.reads}');
      expect(mergeStateFingerprint(caughtUp.sync.mergeState), grownPrint, reason: 'the bind applied the tail incrementally from the verified head');
      expect(_contentHeadValue(caughtUp.sync.mergeState, blockId).toString(), contains('remote-v7'));

      // The tail caught up during the warm bind is persisted incrementally,
      // not merely held in memory until the next full rebuild.
      await caughtUp.dispose();
      deviceB = null;
      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'dev2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      expect(mergeStateFingerprint(deviceB!.sync.mergeState), grownPrint, reason: 'the caught-up tail survives another warm restart');
    });

    test('a late branch on a historical base classifies on the restored metadata; resolution converges both devices', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      final originalVersion = a.sync.mergeState.block(blockId).content.headKeys.single;

      // B joins and edits the block: A accepts v2. Its old v1 remains only
      // in the signed journal and is loaded on demand when the late branch arrives.
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'dev2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final b = deviceB!;
      await saveContentEdit(b, blockId, 'branch-v2');
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot);
      await a.index.watcher!.scanNow();
      await waitForCondition(() => _contentHeadValue(a.sync.mergeState, blockId).toString().contains('branch-v2'), what: 'A to merge B\'s edit');
      final aBeforeRestart = mergeStateFingerprint(a.sync.mergeState);

      // A restarts warm; the historical base must have survived as metadata.
      await a.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
      );
      final warmA = deviceA!;
      expect(warmA.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${warmA.sync.recoveryError.value}');
      expect(warmA.sync.historyCoverageGap.value, isEmpty);
      expect(mergeStateFingerprint(warmA.sync.mergeState), aBeforeRestart);

      // B writes a LATE BRANCH on the historical base (v1), concurrent with
      // its own v2 head.
      final store = b.sync.writerState!;
      final txId = TransactionId(b.streamId, store.ownHead.lastSeq + 1);
      await b.sync.publishSave(
        changes: [
          FieldValueChange(
            blockId: blockId,
            field: 'content',
            base: [ValueVersionId.parse(originalVersion)],
            version: ValueVersionId(txId, 0),
            value: const [
              {'type': 'text', 'text': 'late-branch-on-v1'},
            ],
            policy: 'conflict',
          ),
        ],
        affectedBlockIds: [blockId],
        txId: txId,
      );
      expect(b.sync.fieldConflicts.value.where((c) => c.blockId == blockId), hasLength(1));

      // A (warm-restored) classifies the branch from the restored metadata:
      // the same conflict appears, and the explicit resolution converges.
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot);
      await warmA.index.watcher!.scanNow();
      await waitForCondition(() => warmA.sync.fieldConflicts.value.any((c) => c.blockId == blockId), what: 'the restored state to surface the conflict');
      final conflict = warmA.sync.fieldConflicts.value.singleWhere((c) => c.blockId == blockId);
      await warmA.sync.resolveFieldConflict(conflict, const [
        {'type': 'text', 'text': 'resolved-on-A'},
      ]);
      final aPrint = mergeStateFingerprint(warmA.sync.mergeState);

      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      await b.index.watcher!.scanNow();
      await waitForCondition(() => mergeStateFingerprint(b.sync.mergeState) == aPrint, what: 'B to converge on A\'s resolution');
      expect(b.sync.fieldConflicts.value.where((c) => c.blockId == blockId), isEmpty, reason: 'the resolution cleared the conflict everywhere');
      expect(_contentHeadValue(b.sync.mergeState, blockId).toString(), contains('resolved-on-A'));
    });

    test('tombstoned blocks stay deleted across a warm restart and keep not resurrecting', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final a = deviceA!;
      final (:pageId) = await a.sync.createPage(title: 'doomed');
      final state = a.sync.mergeState;
      final doomedBlock = MergeEngine().orderedChildren(state, pageId).single;

      final store = a.sync.writerState!;
      final txId = TransactionId(a.streamId, store.ownHead.lastSeq + 1);
      final rootBase = a.sync.captureBase(pageId);
      final childBase = a.sync.captureBase(doomedBlock);
      await a.sync.publishSave(
        changes: [
          DeleteBlocksChange(blockId: pageId, base: rootBase.baseFor('placement'), version: ValueVersionId(txId, 0)),
          DeleteBlocksChange(blockId: doomedBlock, base: childBase.baseFor('placement'), version: ValueVersionId(txId, 1)),
        ],
        affectedBlockIds: [pageId, doomedBlock],
        txId: txId,
      );
      expect(a.sync.mergeState.block(doomedBlock).retired, isTrue);
      expect(a.sync.mergeState.block(doomedBlock).tombstone, isNotNull);
      final before = mergeStateFingerprint(a.sync.mergeState);

      await a.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final restarted = deviceA!;
      expect(restarted.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${restarted.sync.recoveryError.value}');
      expect(restarted.sync.historyCoverageGap.value, isEmpty);
      expect(mergeStateFingerprint(restarted.sync.mergeState), before, reason: 'the tombstone and its base metadata restored exactly');
      expect(restarted.sync.mergeState.block(doomedBlock).retired, isTrue, reason: 'the deleted block stays deleted');
      expect(restarted.sync.mergeState.block(doomedBlock).tombstone, isNotNull);
      expect(restarted.sync.readPage(pageId), isNull);
      expect(restarted.sync.listPages(), hasLength(1), reason: 'only the welcome page remains in the catalog');
    });

    test('a corrupt or schema-mismatched cache falls back to full replay; writer state and the unsaved branch are untouched', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      await saveContentEdit(a, blockId, 'corrupt-v2');

      // An unsaved editing branch (durable WAL, no save): the cache reset
      // must never touch it.
      final page = await a.pageSystem.loadPage(a.sync.listPages().singleWhere((page) => page.rootProps['title'] == 'welcome').pageId);
      final textBlock = page.rootBlocks.single as TextBlockEntity;
      final text = textBlock.computeAllSegmentsText();
      a.pageSystem.activePageId.value = page.id;
      page.selection.value = SingleCursorSelectionEntity(
        cursorPos: CursorPositionInTextBlock(blockId: textBlock.id, segmentIndex: 0, offset: text.length),
      );
      a.pageSystem.editing.insertText(text.length, 'UNSAVED-DRAFT');
      await waitForCondition(() => a.sync.writerState!.loadBranches().records.isNotEmpty, what: 'the unsaved branch to become durable in the WAL');
      final branchIds = a.sync.writerState!.loadBranches().records.map((r) => r.branchId).toList();

      final head = a.sync.writerState!.ownHead;
      final before = mergeStateFingerprint(a.sync.mergeState);

      Future<void> corrupt(void Function(Database db) mutate) async {
        final indexPath = p.join(a.vaultRootPath, '.noetec', 'cache', 'index.sqlite');
        final db = sqlite3.open(indexPath);
        try {
          mutate(db);
        } finally {
          db.close();
        }
      }

      Future<RuntimeTestDevice> rebindAfterFault(RuntimeTestDevice previous) async {
        await previous.dispose();
        deviceA = null;
        final bound = await RuntimeTestDevice.bind(
          vaultA.root,
          isVaultCreation: true,
          user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
          privateKey: registries.ownerKeys.privateKeyBase64Url,
          device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
          ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        );
        deviceA = bound;
        return bound;
      }

      // 1) A corrupt cache row: garbage JSON fails the integrity gate.
      await corrupt((db) => db.execute("UPDATE merge_state_blocks SET block_json = 'not a cache at all' WHERE block_id = (SELECT block_id FROM merge_state_blocks LIMIT 1)"));
      await a.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final afterCorrupt = deviceA!;
      expect(afterCorrupt.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${afterCorrupt.sync.recoveryError.value}');
      expect(afterCorrupt.sync.historyCoverageGap.value, isEmpty);
      expect(mergeStateFingerprint(afterCorrupt.sync.mergeState), before, reason: 'the full replay rebuilt exactly the accepted state');
      expect(afterCorrupt.sync.writerState!.ownHead.lastSeq, head.lastSeq, reason: 'writer state is never touched by a cache reset');
      expect(afterCorrupt.sync.restoredBranches.keys.toList()..sort(), branchIds, reason: 'unsaved branches are never rebased or dropped');

      // 2) A schema-version mismatch discards the whole disposable index.
      await corrupt((db) => db.execute('PRAGMA user_version = 2'));
      final printBeforeMismatch = mergeStateFingerprint(afterCorrupt.sync.mergeState);
      await afterCorrupt.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final afterMismatch = deviceA!;
      expect(afterMismatch.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${afterMismatch.sync.recoveryError.value}');
      expect(mergeStateFingerprint(afterMismatch.sync.mergeState), printBeforeMismatch);
      expect(afterMismatch.sync.writerState!.ownHead.lastSeq, head.lastSeq);

      // The vault is fully operational after the initial fallbacks.
      await saveContentEdit(afterMismatch, blockId, 'corrupt-v3');
      expect(_contentHeadValue(afterMismatch.sync.mergeState, blockId).toString(), contains('corrupt-v3'));
      final operationalHead = afterMismatch.sync.writerState!.ownHead.lastSeq;

      // A numeric cache marker is invalid even though the SQLite schema itself
      // still has the fixed zero development marker.
      final beforeMarkerFault = mergeStateFingerprint(afterMismatch.sync.mergeState);
      await corrupt((db) => db.execute('UPDATE merge_state_meta SET development_marker = 3 WHERE id = 1'));
      final afterMarkerFault = await rebindAfterFault(afterMismatch);
      expect(mergeStateFingerprint(afterMarkerFault.sync.mergeState), beforeMarkerFault);
      expect(afterMarkerFault.sync.writerState!.ownHead.lastSeq, operationalHead);
      expect(afterMarkerFault.sync.restoredBranches.keys.toList()..sort(), branchIds);

      // Change the complete canonical declarations while deliberately fixing
      // their integrity hash. The schema gate, not a hash accident, forces
      // full verified replay without partial application.
      final beforeDeclarationFault = mergeStateFingerprint(afterMarkerFault.sync.mergeState);
      await corrupt((db) {
        final row = db.select('SELECT schemas_json, identity_conflicts_json, stream_heads_json FROM merge_state_meta WHERE id = 1').single;
        final declarations = jsonDecode(row['schemas_json'] as String) as Map<String, dynamic>;
        final properties = declarations['properties'] as Map<String, dynamic>;
        properties['props.status'] = {'policy': 'lww', 'reference': false};
        final schemasJson = utf8.decode(canonicalJson.encode(declarations));
        final metaHash = MergeStateCodec.hashOf(utf8.decode(canonicalJson.encode([schemasJson, row['identity_conflicts_json'], row['stream_heads_json']])));
        db.execute('UPDATE merge_state_meta SET schemas_json = ?, meta_hash = ? WHERE id = 1', [schemasJson, metaHash]);
      });
      final afterDeclarationFault = await rebindAfterFault(afterMarkerFault);
      expect(afterDeclarationFault.sync.status.value, VaultRuntimeStatus.ready);
      expect(afterDeclarationFault.sync.historyCoverageGap.value, isEmpty);
      expect(mergeStateFingerprint(afterDeclarationFault.sync.mergeState), beforeDeclarationFault);
      expect(afterDeclarationFault.sync.writerState!.ownHead.lastSeq, operationalHead);
      expect(afterDeclarationFault.sync.restoredBranches.keys.toList()..sort(), branchIds);
    });

    test('crash after the journal but before derived-state completion recovers with a warm cache and a torn active file', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      await saveContentEdit(a, blockId, 'crashy-v2');
      final before = mergeStateFingerprint(a.sync.mergeState);

      // Drive the REAL stage APIs to the journal stage and stop — exactly
      // the durable state a crash leaves (the cache row still covers only
      // the prefix below this transaction).
      final store = a.sync.writerState!;
      final streamId = a.streamId;
      final head = store.ownHead;
      final txId = TransactionId(streamId, head.lastSeq + 1);
      final base = a.sync.captureBase(blockId);
      final changes = SaveTransactionBuilder().buildChanges(
        txId: txId,
        base: [base],
        current: [
          BlockSaveState(
            blockId: blockId,
            type: 'paragraph',
            content: const [
              {'type': 'text', 'text': 'recovered-after-journal'},
            ],
            parentId: base.parentId,
            orderKey: base.orderKey,
          ),
        ],
      );
      final tx = SyncTransaction(streamId: streamId, seq: txId.seq, hlcKey: a.hlc.now().toKey(), parents: [TransactionId(streamId, head.lastSeq)], changes: changes);
      final exactBytes = const SyncTransactionCodec().encode(tx);
      store.beginPublication(transaction: tx, exactBytes: exactBytes, affectedBlockIds: [blockId]);
      final journal = OutboxSegmentPublisher(store: store, crypto: CryptoServiceImpl(), privateKeyBase64Url: registries.ownerKeys.privateKeyBase64Url, streamId: streamId);
      final published = await journal.appendAndPublish(tx);
      store.markJournalPublished(tx.seq, headContentHash: published.contentHash, coveredBytes: published.coveredBytes);
      expect(store.pendingPublications(), hasLength(1));

      // Tear the active file on top of the crash.
      final activePath = activeSegmentPath(a.syncRootPath, streamId, store.ownHead.activeSegmentId);
      final file = File(activePath);
      final fullBytes = await file.readAsBytes();
      await file.writeAsBytes(fullBytes.sublist(0, fullBytes.length ~/ 2), flush: true);

      await a.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final restarted = deviceA!;
      expect(restarted.sync.status.value, VaultRuntimeStatus.ready, reason: 'recoveryError=${restarted.sync.recoveryError.value}');
      expect(restarted.sync.recoveryPending.value, isFalse);
      expect(restarted.sync.writerState!.pendingPublications(), isEmpty);
      expect(restarted.sync.historyCoverageGap.value, isEmpty);
      expect(_contentHeadValue(restarted.sync.mergeState, blockId).toString(), contains('recovered-after-journal'));
      expect(mergeStateFingerprint(restarted.sync.mergeState), isNot(before));

      // And the next warm restart is warm again: the cache now covers the
      // recovered transaction.
      final printAfter = mergeStateFingerprint(restarted.sync.mergeState);
      await restarted.dispose();
      deviceA = null;
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final second = deviceA!;
      expect(second.sync.status.value, VaultRuntimeStatus.ready);
      expect(second.sync.historyCoverageGap.value, isEmpty);
      expect(mergeStateFingerprint(second.sync.mergeState), printAfter);
    });
  });

  group('save/round serialization —', () {
    test('a save blocked in its journal stage serializes a concurrent round and a second save: no interleave, no partial cache, no positions newer than state', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      final gated = GatedPublisher(IoSegmentPublisher());
      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        segmentPublisher: gated,
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      await runIdleSyncRound(a);
      final headBefore = a.sync.writerState!.ownHead.lastSeq;
      final printBefore = mergeStateFingerprint(a.sync.mergeState);

      // Start a save and a second save (via createPage) with the journal
      // publisher gated: the first save blocks inside its §12 journal stage,
      // after the durable outbox record + head advance.
      gated.close();
      final s1 = saveContentEdit(a, blockId, 'serial-1');
      final s2 = a.sync.createPage(title: 'mid-save page');
      await waitForCondition(() => gated.published.isNotEmpty, what: 'the save to reach the gated publisher');
      await waitForCondition(() => a.sync.writerState!.pendingPublications().length == 1, what: 'the durable outbox record');

      // Mid-save invariants: neither save reports completion (no false
      // clean), and the warm cache holds NO partial publication — nothing
      // may interleave between the journal stage and the merge/index stage.
      var s1Done = false;
      var s2Done = false;
      unawaited(s1.then((_) => s1Done = true));
      unawaited(s2.then((_) => s2Done = true, onError: (Object e) => s2Done = true));
      final midCache = await a.index.loadMergeStateCache();
      expect(mergeStateFingerprint(midCache!), printBefore, reason: 'the cache must not gain a partial publication mid-save');

      // A round requested now must wait for the whole save chain instead of
      // observing (and persisting) a half-published state.
      final round = a.sync.runSyncRound();
      var roundDone = false;
      unawaited(round.then((_) => roundDone = true));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(roundDone, isFalse, reason: 'the round must not interleave into the in-flight save stage chain');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(s1Done, isFalse);
      expect(s2Done, isFalse);
      expect(a.sync.writerState!.pendingPublications(), hasLength(1), reason: 'exactly the in-flight publication is durable');

      gated.release();
      final s1Pub = await s1;
      final s2Result = await s2;
      final roundResult = await round;
      expect(s1Pub.recoveryContinued, isFalse);
      expect(s2Result.pageId, isNotEmpty);
      expect(roundResult, isNotNull);
      expect(s1Pub.transaction.seq, headBefore + 1);
      expect(a.sync.writerState!.ownHead.lastSeq, headBefore + 2, reason: 'two fully serialized saves — no interleaved seq fork');
      expect(a.sync.recoveryPending.value, isFalse);
      expect(a.sync.writerState!.pendingPublications(), isEmpty);

      // Final invariants: the cache is exactly the merged state and no
      // cached position claims history the state does not cover.
      final cache = await a.index.loadMergeStateCache();
      expect(mergeStateFingerprint(cache!), mergeStateFingerprint(a.sync.mergeState));
      await _expectPositionsNeverNewerThanState(a);
      expect(_contentHeadValue(a.sync.mergeState, blockId).toString(), contains('serial-1'));
    });

    test('a round requested while a round is in flight returns null and the delivery is merged by the follow-up pass', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportFactory: (_) => SlowTransport(FileSyncTransport(remoteSyncRoot: vaultB.syncRoot)),
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'dev2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final b = deviceB!;
      await saveContentEdit(b, blockId, 'follow-1');
      await runIdleSyncRound(a);
      expect(_contentHeadValue(a.sync.mergeState, blockId).toString(), contains('follow-1'));

      // The slow transport keeps the round in flight; a request that arrives
      // mid-flight returns null (unchanged semantics) and must be coalesced
      // into a follow-up pass, not dropped.
      final round1 = a.sync.runSyncRound();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await a.sync.runSyncRound(), isNull, reason: 'mid-flight request coalesces');
      await saveContentEdit(b, blockId, 'follow-2');
      final result = await round1;
      expect(result, isNotNull);
      expect(result!.appliedTransactions, greaterThanOrEqualTo(1), reason: 'the follow-up pass inside the awaited chain merged the delivery');
      expect(_contentHeadValue(a.sync.mergeState, blockId).toString(), contains('follow-2'));
      await _expectPositionsNeverNewerThanState(a);
    });
  });
}

int _cacheSavedAtMs(String vaultRoot) {
  final db = sqlite3.open(IndexStore.indexFilePathFor(vaultRoot));
  try {
    return db.select('SELECT saved_at_ms FROM merge_state_meta WHERE id = 1').single['saved_at_ms'] as int;
  } finally {
    db.close();
  }
}
