// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Stage-8 regressions on the real production harness (STORAGE_REDESIGN_PLAN.md
// этап 8): partial/stale Dropbox-style delivery against cached positions,
// late CAS blob delivery, segment rotation, fresh-device full-replay bind,
// materialization edge cases, and save-during-gap refusal. Every scenario
// runs the real SyncV3System + writer state + segments + seals + crypto +
// filesystem over real temp vaults.

// ignore_for_file: avoid_print

// ignore: depend_on_referenced_packages
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/page_v4_file_name.dart';

import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/blob_publication.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_system.dart';
import 'package:path/path.dart' as p;

import 'stage7_harness.dart';
import 'sync_v3_stage4_harness.dart' show buildRegistries, createVault, dev1, dev2, userA;

final _crypto = CryptoServiceImpl();

/// A convergence fingerprint of a merge-state: the SHA-256 of its canonical
/// snapshot bytes — identical on every device for the same verified history.
String _stateFingerprint(MergeState state) => sha256.convert(canonicalJson.encode(state.canonicalSnapshot(includeCoveredMetadata: false))).toString();

Future<String> _projectionTextOf(Stage7Device dev, String pageId) async {
  final pagesDir = Directory(p.join(dev.vaultRootPath, 'pages'));
  await for (final entity in pagesDir.list()) {
    if (entity is File && p.basename(entity.path).endsWith('.$pageId${PageV4FileName.extension}')) {
      return entity.readAsString();
    }
  }
  throw StateError('no projection for $pageId');
}

/// Runs one sync round on [dev], retrying while the immediate post-bind round
/// is still in flight (a concurrent [SyncV3System.runSyncRound] returns null).
Future<SyncRoundResult> _waitForNonNullRound(Stage7Device dev) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    final round = await dev.sync.runSyncRound();
    if (round != null) return round;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('timed out waiting for a sync round');
}

void main() {
  late Directory tempDir;
  Stage7Device? deviceA;
  Stage7Device? deviceB;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-stage8-');
  });

  tearDown(() async {
    await deviceA?.dispose();
    await deviceB?.dispose();
    deviceA = null;
    deviceB = null;
    await tempDir.delete(recursive: true);
  });

  group('partial/stale Dropbox-style delivery —', () {
    test('missing middle history below a cached position: partial state is never shown as complete; projections are preserved until the bytes arrive', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
      );
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final a = deviceA!;
      final b = deviceB!;

      // B edits the shared welcome block 5 times; A accepts all of them, so
      // A's index caches B's stream position at seq 5.
      final blockId = await welcomeBlockId(b.sync);
      for (var i = 1; i <= 5; i++) {
        await saveContentEdit(b, blockId, 'FULL-CONTENT-v$i');
      }
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot);
      final round = await a.sync.runSyncRound();
      expect(round!.failures, isEmpty);
      final fullText = await welcomeProjectionText(a);
      expect(fullText, contains('FULL-CONTENT-v5'));

      // The external file sync now shows A only the FIRST TWO transactions
      // of B's stream (partial redelivery: later bytes temporarily absent).
      // A's cached position (seq 5) stays in the index across the restart.
      await a.dispose();
      deviceA = null;
      final bStreamDir = Directory(p.join(vaultA.syncRoot, 'streams', b.streamId.canonical));
      final activeBytes = await File(p.join(bStreamDir.path, 'seg-0001.active.jsonl')).readAsBytes();
      const codec = SegmentCodec();
      final read = await codec.readAndVerify(
        activeBytes,
        SegmentReadRequest(streamId: b.streamId, segmentId: 'seg-0001', publicKeyBase64Url: registries.ownerKeys.publicKeyBase64Url, sealedFile: false),
        _crypto,
      );
      final fullSegment = switch (read) {
        SegmentReadValid(:final segment) => segment,
        SegmentReadInvalid(:final rejection) => throw StateError('B segment failed to verify: $rejection'),
      };
      final prefix = fullSegment.transactions.where((tx) => tx.seq <= 2).toList();
      expect(prefix, hasLength(2));
      final writer = SegmentOwnerWriter(streamId: b.streamId, segmentId: 'seg-0001', privateKeyBase64Url: registries.ownerKeys.privateKeyBase64Url, crypto: _crypto);
      var sealedBytes = <int>[];
      for (final tx in prefix) {
        sealedBytes = await writer.append(tx);
      }
      sealedBytes = await writer.finalize();
      // Replace the whole delivered stream directory with the partial file.
      await bStreamDir.delete(recursive: true);
      await bStreamDir.create(recursive: true);
      await File(p.join(bStreamDir.path, sealedSegmentFileName('seg-0001'))).writeAsBytes(sealedBytes, flush: true);

      // Restart A against an EMPTY peer: no new bytes can arrive.
      final emptyPeer = Directory(p.join(tempDir.path, 'empty-peer'));
      deviceA = await Stage7Device.bind(
        Directory(vaultA.root.path),
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: emptyPeer.path,
      );
      final restarted = deviceA!;

      // The gap is detected and surfaced explicitly — the partial state is
      // NEVER presented as complete.
      expect(restarted.sync.status.value, SyncV3Status.ready);
      expect(restarted.sync.historyCoverageGap.value, isNotEmpty);
      expect(restarted.sync.historyCoverageGap.value.single, contains(b.streamId.canonical));
      // The projection on disk was PRESERVED (still the full content), not
      // rewritten from the partial materialization (which only knows v2).
      expect(await welcomeProjectionText(restarted), contains('FULL-CONTENT-v5'));
      expect(restarted.sync.mergeState.transactions.values.where((tx) => tx.streamId == b.streamId).length, 2);

      // The missing bytes arrive (full stream redelivered into the local
      // mirror). The watcher observes the change and the gap heals: state
      // completes, projections stay correct, the pending flag clears.
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot);
      await restarted.index.watcher!.scanNow();
      await waitForCondition(() => restarted.sync.historyCoverageGap.value.isEmpty, what: 'coverage gap to clear');
      expect(restarted.sync.historyCoverageGap.value, isEmpty);
      expect(restarted.sync.mergeState.transactions.values.where((tx) => tx.streamId == b.streamId).length, 5);
      expect(await welcomeProjectionText(restarted), contains('FULL-CONTENT-v5'));
    });

    test('stale redelivery of an older active and a torn last line never regress accepted state', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
      );
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final a = deviceA!;
      final b = deviceB!;

      final blockId = await welcomeBlockId(b.sync);
      await saveContentEdit(b, blockId, 'CURRENT-v2');
      await saveContentEdit(b, blockId, 'CURRENT-v3');
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot);
      final round = await a.sync.runSyncRound();
      expect(round!.failures, isEmpty);
      expect(await welcomeProjectionText(a), contains('CURRENT-v3'));

      // Stale redelivery: the local mirror reverts to the v2-era bytes
      // (Dropbox conflict copy or an old device re-uploading). Cached
      // positions must ignore it without rolling anything back.
      final bStreamDir = Directory(p.join(vaultA.syncRoot, 'streams', b.streamId.canonical));
      final activeFile = File(p.join(bStreamDir.path, 'seg-0001.active.jsonl'));
      final currentBytes = await activeFile.readAsBytes();
      final staleBytes = currentBytes.sublist(0, currentBytes.length - 1);
      await activeFile.writeAsBytes(staleBytes, flush: true);
      final staleRound = await a.sync.runSyncRound();
      expect(staleRound, isNotNull);
      expect(await welcomeProjectionText(a), contains('CURRENT-v3'));

      // Torn last line of a redelivered newer file: not applied, prior
      // verified state untouched.
      await activeFile.writeAsBytes(currentBytes.sublist(0, currentBytes.length - 3), flush: true);
      final tornRound = await a.sync.runSyncRound();
      expect(tornRound, isNotNull);
      expect(await welcomeProjectionText(a), contains('CURRENT-v3'));
      // The own stream is unaffected and keeps publishing.
      final aBlock = await welcomeBlockId(a.sync);
      await saveContentEdit(a, aBlock, 'A-OWN-EDIT');
      expect(a.sync.writerState!.ownHead.lastSeq, 2);
    });
  });

  group('late CAS blob delivery —', () {
    test('a blob object arriving after its transaction wakes the watcher and clears the waiting state', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
      );
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final a = deviceA!;
      final b = deviceB!;

      // A saves a block referencing a blob object; the object is published
      // locally BEFORE the journal entry (§12 step 2).
      final source = File(p.join(tempDir.path, 'attachment.bin'))..parent.createSync(recursive: true);
      final payload = List<int>.generate(2048, (i) => i % 251);
      await source.writeAsBytes(payload, flush: true);
      final reference = BlobReference(
        algorithm: 'sha256',
        hash: sha256.convert(payload).toString(),
        size: payload.length,
        mime: 'application/octet-stream',
        name: 'attachment.bin',
      );
      final pageId = a.ids.generateId();
      final blockId = a.ids.generateId();
      await a.sync.publishSave(
        changes: [
          CreateBlockChange(blockId: pageId, type: 'page', parentId: null, orderKey: 'z', props: const {'title': 'attachment'}),
          CreateBlockChange(
            blockId: blockId,
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'n',
            content: [
              {'type': 'text', 'text': 'see attachment'},
              {'type': 'blob', ...reference.toJson()},
            ],
          ),
        ],
        affectedBlockIds: [pageId, blockId],
        requiredBlobs: [RequiredBlob(reference: reference, sourcePath: source.path)],
      );

      // The external sync has delivered ONLY the stream file to the shared
      // folder so far; the object itself is still on its way.
      final objectPath = BlobStore(syncRoot: vaultA.syncRoot).objectPathFor(reference.hash);
      final objectBytes = await File(objectPath).readAsBytes();
      await File(objectPath).delete();

      // B receives the transaction: applied, reference waiting.
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      final round = await b.sync.runSyncRound();
      expect(round!.failures, isEmpty);
      expect(b.sync.mergeState.blocks.containsKey(blockId), isTrue);
      expect(round.blobs.pending, hasLength(1));
      expect(b.sync.waitingBlobs.value, hasLength(1));

      // The object arrives (shared folder + B's local mirror). No stream file
      // changed — ONLY the blob delivery. The watcher must notice and the
      // next round must fetch and verify the object.
      await Directory(p.dirname(objectPath)).create(recursive: true);
      await File(objectPath).writeAsBytes(objectBytes, flush: true);
      final localObjectPath = BlobStore(syncRoot: vaultB.syncRoot).objectPathFor(reference.hash);
      await Directory(p.dirname(localObjectPath)).create(recursive: true);
      await File(localObjectPath).writeAsBytes(objectBytes, flush: true);

      await b.index.watcher!.scanNow();
      await waitForCondition(() => b.sync.waitingBlobs.value.isEmpty, what: 'waitingBlobs to clear');
      expect(b.sync.waitingBlobs.value, isEmpty);
      expect(await BlobStore(syncRoot: vaultB.syncRoot).hasObject(reference.hash), isTrue);
    });
  });

  group('segment rotation —', () {
    test('an overgrown active segment is sealed and continued in a new segment; restart and a peer both read the rotated stream without a fork', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
        activeSegmentRotationThreshold: 2048,
      );
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final a = deviceA!;

      final blockId = await welcomeBlockId(a.sync);
      // ~30 saves of ~300 bytes each force at least one rotation at 2 KiB.
      for (var i = 1; i <= 30; i++) {
        await saveContentEdit(a, blockId, 'ROTATION-HISTORY-${'x' * 220} v$i');
      }

      final head = a.sync.writerState!.ownHead;
      expect(head.activeSegmentId, isNot('seg-0001'));
      final streamDir = Directory(p.join(vaultA.syncRoot, 'streams', a.streamId.canonical));
      final sealedFiles = await streamDir.list().where((e) => e is File && e.path.endsWith('.sealed.jsonl')).length;
      final activeFiles = await streamDir.list().where((e) => e is File && e.path.endsWith('.active.jsonl')).length;
      expect(sealedFiles, greaterThanOrEqualTo(1));
      expect(activeFiles, 1);
      // Rotation advanced writer state to a fresh active segment with a
      // reset content identity (the order proof for readers is the
      // contiguous signed sequence range, not a hash chain).
      expect(a.sync.historyCoverageGap.value, isEmpty);
      final stateHashBeforeRestart = _stateFingerprint(a.sync.mergeState);

      // Full restart: multi-segment materialization, no gap, same state.
      await a.dispose();
      deviceA = null;
      deviceA = await Stage7Device.bind(
        Directory(vaultA.root.path),
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
        activeSegmentRotationThreshold: 2048,
      );
      final restarted = deviceA!;
      expect(restarted.sync.historyCoverageGap.value, isEmpty);
      expect(_stateFingerprint(restarted.sync.mergeState), stateHashBeforeRestart);
      expect(restarted.sync.writerState!.ownHead.lastSeq, 31);

      // The peer reads the rotated stream: sealed history + active
      // continuation, no fork, no gap, full content.
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      final round = await deviceB!.sync.runSyncRound();
      expect(round!.failures, isEmpty);
      expect(round.streams.where((s) => s.status == StreamSyncStatus.suspended), isEmpty);
      expect(deviceB!.sync.historyCoverageGap.value, isEmpty);
      expect(await welcomeProjectionText(deviceB!), contains('ROTATION-HISTORY'));
      expect(deviceB!.sync.mergeState.appliedStreamHead(restarted.streamId.canonical), restarted.sync.mergeState.appliedStreamHead(restarted.streamId.canonical));
      expect(_stateFingerprint(deviceB!.sync.mergeState), stateHashBeforeRestart);

      // Live continuation after rotation: B still receives A's new active
      // growth without a fork.
      await saveContentEdit(restarted, blockId, 'AFTER-ROTATION-CONTINUATION');
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      final second = await deviceB!.sync.runSyncRound();
      expect(second!.failures, isEmpty);
      expect(await welcomeProjectionText(deviceB!), contains('AFTER-ROTATION-CONTINUATION'));
    });
  });

  group('fresh device full-replay bind —', () {
    test('a fresh device materializes the delivered history at bind: ready, converged byte-for-byte, no fabricated welcome, clean round', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultC = await createVault(Directory(tempDir.path), 'vaultC', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      for (var i = 1; i <= 12; i++) {
        await saveContentEdit(a, blockId, 'REPLAY-CONTENT-v$i');
      }

      // The external file sync delivers EVERYTHING (streams + blobs) to the
      // fresh device's local mirror before it ever binds.
      await copyStreams(vaultA.syncRoot, vaultC.syncRoot);

      deviceB = await Stage7Device.bind(
        vaultC.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final c = deviceB!;

      expect(c.sync.status.value, SyncV3Status.ready, reason: c.sync.recoveryError.value);
      expect(c.sync.historyCoverageGap.value, isEmpty);
      // The state converges byte-for-byte with the publisher's — the full
      // local replay at bind IS the only bootstrap path.
      expect(_stateFingerprint(c.sync.mergeState), _stateFingerprint(a.sync.mergeState));
      expect(c.sync.mergeState.transactions.length, a.sync.mergeState.transactions.length);
      // And the JSON projection is identical — no second welcome page, no
      // partial content.
      expect(await welcomeProjectionText(c), await welcomeProjectionText(a));
      final pageRoots = c.sync.mergeState.blocks.values.where((b) => b.type.headKeys.length == 1 && b.type.versions[b.type.headKeys.first]?.value == 'page').length;
      expect(pageRoots, 1, reason: 'the fresh device must not create a second welcome page');
      // A joined device NEVER publishes at bind: the welcome page exists only
      // through the explicit vault-creation intent, never a page heuristic.
      expect(c.sync.writerState!.ownHead.lastSeq, 0, reason: 'no fabricated welcome on a joined device');

      // An ordinary round afterwards is clean too (the immediate post-bind
      // round may still be in flight; retry until a round actually runs).
      SyncRoundResult? round;
      final roundDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (round == null && DateTime.now().isBefore(roundDeadline)) {
        round = await c.sync.runSyncRound();
        if (round == null) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      expect(round, isNotNull);
      expect(round!.failures, isEmpty);
    });

    test('a remote device overwrites its mutable active head: everyone converges and a fresh device replays the overwritten history with no gap', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultC = await createVault(Directory(tempDir.path), 'vaultC', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
      );
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final a = deviceA!;
      final b = deviceB!;

      // B publishes on a MUTABLE active head — its own page (explicit ids:
      // the harness id counters are per-device and would collide), disjoint
      // from A's edits so the merge converges without an explicit conflict
      // resolution; A learns it.
      const bPageId = 'bbbbbbbb-0000-4000-8000-000000000001';
      const bBlockId = 'bbbbbbbb-0000-4000-8000-000000000002';
      await b.sync.publishSave(
        changes: [
          CreateBlockChange(blockId: bPageId, type: 'page', parentId: null, orderKey: 'bp', props: const {'title': 'b-page'}),
          CreateBlockChange(blockId: bBlockId, type: 'paragraph', parentId: bPageId, orderKey: 'n'),
        ],
        affectedBlockIds: [bPageId, bBlockId],
      );
      expect((await a.sync.runSyncRound())!.failures, isEmpty);

      // A keeps editing while B's head is still the mutable active.
      final aBlockId = await welcomeBlockId(a.sync);
      for (var i = 1; i <= 12; i++) {
        await saveContentEdit(a, aBlockId, 'FROM-A-v$i');
      }

      // B now OVERWRITES its active head (new transactions, same file). The
      // full local replay must see the FINAL bytes, never a torn mix.
      await saveContentEdit(b, bBlockId, 'FROM-B-v3');
      await saveContentEdit(b, bBlockId, 'FROM-B-v4');
      // Both sides catch up through the ordinary log path and converge.
      expect((await a.sync.runSyncRound())!.failures, isEmpty);
      expect((await b.sync.runSyncRound())!.failures, isEmpty);
      expect(_stateFingerprint(a.sync.mergeState), _stateFingerprint(b.sync.mergeState));

      // Deliver everything to the fresh device C and let it bind. Only B's
      // OWN stream is copied from vaultB: its mirror also holds a stale copy
      // of A's early stream from the initial delivery, which must not clobber
      // the fresh A copy.
      final bStreamId = b.streamId;
      await copyStreams(vaultA.syncRoot, vaultC.syncRoot);
      await _copyOneStream(vaultB.syncRoot, vaultC.syncRoot, bStreamId.canonical);
      await b.dispose();
      deviceB = null;

      deviceB = await Stage7Device.bind(
        vaultC.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: 'dddddddd-bbbb-cccc-dddd-eeeeeeeeeeee', name: 'Device C', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      );
      final c = deviceB!;
      expect(c.sync.status.value, SyncV3Status.ready, reason: c.sync.recoveryError.value);
      expect(c.sync.historyCoverageGap.value, isEmpty);
      // Full convergence with both devices — every stream replayed from its
      // own final bytes, no gap, no fork.
      expect(_stateFingerprint(c.sync.mergeState), _stateFingerprint(a.sync.mergeState));
      expect(await welcomeProjectionText(c), contains('FROM-A-v12'));
      // B's page — the stream with the overwritten mutable head — converged.
      expect(await _projectionTextOf(c, bPageId), contains('FROM-B-v4'));
      // An ordinary round afterwards is clean too (the immediate post-bind
      // round may still be in flight; retry until a round actually runs).
      SyncRoundResult? round;
      final roundDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (round == null && DateTime.now().isBefore(roundDeadline)) {
        round = await c.sync.runSyncRound();
        if (round == null) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      expect(round, isNotNull);
      expect(round!.failures, isEmpty);
      expect(c.sync.mergeState.transactions.values.where((tx) => tx.streamId == bStreamId).length, 3);
      expect(c.sync.writerState!.ownHead.lastSeq, 0, reason: 'a joined device never publishes at bind — no fabricated welcome');
    });
  });

  group('materialize legal finalization at bind —', () {
    Future<Stage7Device> bindCreator(
      Directory root, {
      required String transportTarget,
      required int rotationThreshold,
      required ({String publicKeyBase64Url, String privateKeyBase64Url}) ownerKeys,
    }) {
      return Stage7Device.bind(
        root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: ownerKeys.publicKeyBase64Url),
        privateKey: ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: ownerKeys.publicKeyBase64Url,
        transportTarget: transportTarget,
        activeSegmentRotationThreshold: rotationThreshold,
      );
    }

    test('(a) a delivered legal finalization of the cached active head replays the covered prefix — no false gap, save works without a second restart', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      // A saves 6 edits in ONE segment (rotation threshold huge: no sealing).
      deviceA = await bindCreator(vaultA.root, transportTarget: vaultA.syncRoot, rotationThreshold: 1 << 30, ownerKeys: registries.ownerKeys);
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      for (var i = 1; i <= 6; i++) {
        await saveContentEdit(a, blockId, 'FINALIZATION-ONLY-v$i');
      }
      final aHash = _stateFingerprint(a.sync.mergeState);

      // B learns the stream while the head is the ACTIVE segment @7.
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final b = deviceB!;
      // The fresh bind materializes the (still empty) local mirror; the
      // transport catch-up happens in the sync round right after bind.
      await _waitForNonNullRound(b);
      expect(b.sync.mergeState.transactions.length, 7);
      expect(b.sync.historyCoverageGap.value, isEmpty);

      // A seals the segment (rotation at a small-threshold rebind): the
      // sealed file is the legal active→final transition of B's cached head.
      final aStreamId = a.streamId;
      await a.dispose();
      deviceA = null;
      deviceA = await bindCreator(vaultA.root, transportTarget: vaultA.syncRoot, rotationThreshold: 2048, ownerKeys: registries.ownerKeys);
      final resealed = deviceA!;
      expect(_stateFingerprint(resealed.sync.mergeState), aHash);

      // The shared folder delivers ONLY the sealed file (finalization-only).
      final aStreamDir = Directory(p.join(vaultB.syncRoot, 'streams', aStreamId.canonical));
      if (await aStreamDir.exists()) await aStreamDir.delete(recursive: true);
      await aStreamDir.create(recursive: true);
      await File(p.join(vaultA.syncRoot, 'streams', aStreamId.canonical, sealedSegmentFileName('seg-0001'))).copy(p.join(aStreamDir.path, sealedSegmentFileName('seg-0001')));

      // B restarts against an EMPTY peer: no new bytes can arrive.
      final emptyPeer = Directory(p.join(tempDir.path, 'empty-peer-a'));
      await b.dispose();
      deviceB = null;
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: emptyPeer.path,
      );
      final restarted = deviceB!;

      // The legal finalization replays the covered prefix into the empty
      // state: complete history, NO false coverage gap.
      expect(restarted.sync.status.value, SyncV3Status.ready, reason: restarted.sync.recoveryError.value);
      expect(restarted.sync.historyCoverageGap.value, isEmpty);
      expect(restarted.sync.mergeState.appliedStreamHead(StreamId(userA, dev1).canonical), 7, reason: 'the covered frontier is restored without caching the full history');
      expect(_stateFingerprint(restarted.sync.mergeState), aHash);
      expect(await welcomeProjectionText(restarted), contains('FINALIZATION-ONLY-v6'));

      // And the very next save works — no second restart, no stuck gap.
      await saveContentEdit(restarted, blockId, 'SAVE-AFTER-FINALIZATION');
      expect(restarted.sync.writerState!.ownHead.lastSeq, 1);
      expect(await welcomeProjectionText(restarted), contains('SAVE-AFTER-FINALIZATION'));
    });

    test('(b) a sealed segment SPANNING the cached mid-segment active head proves prefix growth at bind — full stateHash, no gap, immediate save', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      // A saves 3 edits; B learns the stream with the head mid-segment @4.
      deviceA = await bindCreator(vaultA.root, transportTarget: vaultA.syncRoot, rotationThreshold: 1 << 30, ownerKeys: registries.ownerKeys);
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      for (var i = 1; i <= 3; i++) {
        await saveContentEdit(a, blockId, 'SPAN-v$i');
      }
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final b = deviceB!;
      // The fresh bind materializes the (still empty) local mirror; the
      // transport catch-up happens in the sync round right after bind.
      await _waitForNonNullRound(b);
      expect(b.sync.mergeState.transactions.length, 4);

      // A saves 3 more (same segment) and then seals it: the sealed file
      // SPANS B's cached head (1..7 over a cached active head @4).
      for (var i = 4; i <= 6; i++) {
        await saveContentEdit(a, blockId, 'SPAN-v$i');
      }
      expect(a.sync.mergeState.transactions.length, 7);
      final aHash = _stateFingerprint(a.sync.mergeState);
      final aStreamId = a.streamId;
      await a.dispose();
      deviceA = null;
      deviceA = await bindCreator(vaultA.root, transportTarget: vaultA.syncRoot, rotationThreshold: 2048, ownerKeys: registries.ownerKeys);
      final resealed = deviceA!;
      expect(_stateFingerprint(resealed.sync.mergeState), aHash);

      // Deliver ONLY the spanning sealed file.
      final aStreamDir = Directory(p.join(vaultB.syncRoot, 'streams', aStreamId.canonical));
      if (await aStreamDir.exists()) await aStreamDir.delete(recursive: true);
      await aStreamDir.create(recursive: true);
      await File(p.join(vaultA.syncRoot, 'streams', aStreamId.canonical, sealedSegmentFileName('seg-0001'))).copy(p.join(aStreamDir.path, sealedSegmentFileName('seg-0001')));

      final emptyPeer = Directory(p.join(tempDir.path, 'empty-peer-b'));
      await b.dispose();
      deviceB = null;
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: emptyPeer.path,
      );
      final restarted = deviceB!;

      expect(restarted.sync.status.value, SyncV3Status.ready, reason: restarted.sync.recoveryError.value);
      expect(restarted.sync.historyCoverageGap.value, isEmpty);
      expect(restarted.sync.mergeState.appliedStreamHead(StreamId(userA, dev1).canonical), 7, reason: 'the covered frontier is restored without caching the full history');
      expect(_stateFingerprint(restarted.sync.mergeState), aHash);
      expect(await welcomeProjectionText(restarted), contains('SPAN-v6'));

      // Immediate save — no second restart needed.
      await saveContentEdit(restarted, blockId, 'SAVE-AFTER-SPAN');
      expect(restarted.sync.writerState!.ownHead.lastSeq, 1);
    });
  });

  group('save during a coverage gap —', () {
    test('publishSave is refused before any durable write; after the heal it works', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
      );
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      deviceB = await Stage7Device.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );
      final a = deviceA!;
      final b = deviceB!;

      final blockId = await welcomeBlockId(b.sync);
      for (var i = 1; i <= 4; i++) {
        await saveContentEdit(b, blockId, 'GAP-CONTENT-v$i');
      }
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot);
      expect((await a.sync.runSyncRound())!.failures, isEmpty);

      // Partial redelivery: only the first transaction arrives before A restarts.
      await a.dispose();
      deviceA = null;
      final bStreamDir = Directory(p.join(vaultA.syncRoot, 'streams', b.streamId.canonical));
      final activeBytes = await File(p.join(bStreamDir.path, 'seg-0001.active.jsonl')).readAsBytes();
      const codec = SegmentCodec();
      final read = await codec.readAndVerify(
        activeBytes,
        SegmentReadRequest(streamId: b.streamId, segmentId: 'seg-0001', publicKeyBase64Url: registries.ownerKeys.publicKeyBase64Url, sealedFile: false),
        _crypto,
      );
      final fullSegment = switch (read) {
        SegmentReadValid(:final segment) => segment,
        SegmentReadInvalid(:final rejection) => throw StateError('B segment failed to verify: $rejection'),
      };
      final writer = SegmentOwnerWriter(streamId: b.streamId, segmentId: 'seg-0001', privateKeyBase64Url: registries.ownerKeys.privateKeyBase64Url, crypto: _crypto);
      var sealedBytes = <int>[];
      for (final tx in fullSegment.transactions.where((tx) => tx.seq <= 1)) {
        sealedBytes = await writer.append(tx);
      }
      sealedBytes = await writer.finalize();
      await bStreamDir.delete(recursive: true);
      await bStreamDir.create(recursive: true);
      await File(p.join(bStreamDir.path, sealedSegmentFileName('seg-0001'))).writeAsBytes(sealedBytes, flush: true);

      final emptyPeer = Directory(p.join(tempDir.path, 'empty-peer-2'));
      deviceA = await Stage7Device.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: emptyPeer.path,
      );
      final restarted = deviceA!;
      expect(restarted.sync.historyCoverageGap.value, isNotEmpty);

      // The save is refused BEFORE any durable write.
      final aBlock = await welcomeBlockId(restarted.sync);
      final store = restarted.sync.writerState!;
      final seqBefore = store.ownHead.lastSeq;
      final txId = TransactionId(restarted.streamId, seqBefore + 1);
      final base = restarted.sync.captureBase(aBlock);
      final changes = SaveTransactionBuilder(schemas: restarted.sync.mergeState.schemas).buildChanges(
        txId: txId,
        base: [base],
        current: [
          BlockSaveState(
            blockId: aBlock,
            type: 'paragraph',
            content: [
              {'type': 'text', 'text': 'SAVE-DURING-GAP'},
            ],
            parentId: base.parentId,
            orderKey: base.orderKey,
          ),
        ],
      );
      expect(() => restarted.sync.publishSave(changes: changes, affectedBlockIds: [aBlock], txId: txId), throwsStateError);
      expect(store.ownHead.lastSeq, seqBefore, reason: 'no sequence number was consumed');
      expect(store.pendingPublications(), isEmpty, reason: 'no durable outbox record was created');

      // The bytes arrive; the gap heals; the same save shape now succeeds.
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot);
      await restarted.index.watcher!.scanNow();
      await waitForCondition(() => restarted.sync.historyCoverageGap.value.isEmpty, what: 'coverage gap to clear');
      await restarted.sync.publishSave(changes: changes, affectedBlockIds: [aBlock], txId: txId);
      expect(restarted.sync.writerState!.ownHead.lastSeq, seqBefore + 1);
    });
  });
}

/// Copies ONE stream directory between sync roots, replacing the target
/// copy of that stream only.
Future<void> _copyOneStream(String fromSyncRoot, String toSyncRoot, String streamCanonical) async {
  final from = Directory(p.join(fromSyncRoot, 'streams', streamCanonical));
  if (!await from.exists()) return;
  final target = Directory(p.join(toSyncRoot, 'streams', streamCanonical));
  if (await target.exists()) await target.delete(recursive: true);
  await target.create(recursive: true);
  for (final file in from.listSync()) {
    if (file is File) {
      await file.copy(p.join(target.path, p.basename(file.path)));
    }
  }
}
