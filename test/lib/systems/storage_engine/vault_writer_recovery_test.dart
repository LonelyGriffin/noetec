// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/storage_engine/vault_writer.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/blob_publication.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/outbox_segment_publisher.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../../../helpers/journal_test_vault.dart' show TestJournalVault, buildRegistries, createVault, dev1, dev2, userA;
import '../../../helpers/vault_runtime_harness.dart';

enum _RotationCrashPoint { afterFinalize, afterActiveDelete }

final class _SimulatedRotationCrash implements Exception {
  const _SimulatedRotationCrash(this.point);

  final _RotationCrashPoint point;

  @override
  String toString() => 'SimulatedRotationCrash: ${point.name}';
}

final class _CrashingRotationPublisher implements SegmentPublisher {
  _CrashingRotationPublisher(this.crashPoint);

  final _RotationCrashPoint crashPoint;
  final IoSegmentPublisher _inner = IoSegmentPublisher();
  bool armed = true;

  @override
  Future<void> publishAtomic(String path, List<int> bytes) async {
    await _inner.publishAtomic(path, bytes);
    if (armed && path.endsWith('.sealed.jsonl')) {
      armed = false;
      if (crashPoint == _RotationCrashPoint.afterActiveDelete) {
        final activeTwin = File(path.replaceAll('.sealed.jsonl', '.active.jsonl'));
        if (await activeTwin.exists()) await activeTwin.delete();
      }
      throw _SimulatedRotationCrash(crashPoint);
    }
  }
}

void main() {
  late Directory tempDir;
  RuntimeTestDevice? deviceA;
  RuntimeTestDevice? deviceB;

  Future<RuntimeTestDevice> bindA({
    required ({List<int> usersJson, Map<String, List<int>> deviceJsons, ({String publicKeyBase64Url, String privateKeyBase64Url}) ownerKeys}) registries,
    required TestJournalVault vault,
    SegmentPublisher? publisher,
    int rotationThreshold = 1 << 30,
  }) {
    return RuntimeTestDevice.bind(
      vault.root,
      isVaultCreation: true,
      user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
      privateKey: registries.ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      segmentPublisher: publisher,
      activeSegmentRotationThreshold: rotationThreshold,
      syncDebounce: const Duration(hours: 1),
    );
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-writer-recovery-');
  });

  tearDown(() async {
    await deviceA?.dispose();
    await deviceB?.dispose();
    deviceA = null;
    deviceB = null;
    await tempDir.delete(recursive: true);
  });

  group('CAS recovery guard —', () {
    test('a recorded outbox row republishes a missing CAS object from its durable sourcePath before the journal', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      deviceA = await bindA(registries: registries, vault: vault);
      final a = deviceA!;

      final source = File(p.join(tempDir.path, 'staging', 'payload.bin'));
      await source.parent.create(recursive: true);
      final payload = List<int>.generate(1024, (i) => (i * 7) % 256);
      await source.writeAsBytes(payload, flush: true);
      final reference = BlobReference(algorithm: 'sha256', hash: sha256.convert(payload).toString(), size: payload.length, mime: 'application/octet-stream', name: 'payload.bin');
      const pageId = 'aaaaaaaa-0000-4000-8000-0000000000c1';
      const blockId = 'aaaaaaaa-0000-4000-8000-0000000000c2';
      final txId = TransactionId(a.streamId, a.sync.writerState!.ownHead.lastSeq + 1);
      final tx = SyncTransaction(
        streamId: a.streamId,
        seq: txId.seq,
        hlcKey: a.hlc.now().toKey(),
        parents: [TransactionId(a.streamId, txId.seq - 1)],
        changes: [
          CreateBlockChange(blockId: pageId, type: 'page', parentId: null, orderKey: 'z', props: const {'title': 'with-blob'}),
          CreateBlockChange(
            blockId: blockId,
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'n',
            content: [
              {'type': 'blob', ...reference.toJson()},
            ],
          ),
        ],
      );
      final exactBytes = const SyncTransactionCodec().encode(tx);
      // Crash at §12 step 1: the outbox row is durable, nothing else ran.
      a.sync.writerState!.beginPublication(
        transaction: tx,
        exactBytes: exactBytes,
        affectedBlockIds: [pageId, blockId],
        requiredBlobs: [RequiredBlob(reference: reference, sourcePath: source.path)],
      );
      expect(await BlobStore(syncRoot: vault.syncRoot).hasObject(reference.hash), isFalse);
      await a.dispose();
      deviceA = null;

      deviceA = await bindA(registries: registries, vault: vault);
      final restarted = deviceA!;
      expect(restarted.sync.status.value, VaultRuntimeStatus.ready, reason: restarted.sync.recoveryError.value);
      expect(restarted.sync.recoveryPending.value, isFalse);
      expect(restarted.sync.writerState!.pendingPublications(), isEmpty);
      expect(await BlobStore(syncRoot: vault.syncRoot).hasObject(reference.hash), isTrue, reason: 'recovery must restore the missing CAS object before republishing the journal');
      expect(restarted.sync.mergeState.blocks.containsKey(blockId), isTrue);
    });

    test('a v4 pending row with a missing or changed blob source fails recovery-pending before the journal until the source is restored', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      deviceA = await bindA(registries: registries, vault: vault);
      final a = deviceA!;

      final source = File(p.join(tempDir.path, 'staging', 'recoverable.bin'));
      await source.parent.create(recursive: true);
      final payload = [1, 2, 3, 4, 5];
      await source.writeAsBytes(payload, flush: true);
      final reference = BlobReference(algorithm: 'sha256', hash: sha256.convert(payload).toString(), size: payload.length);
      final txId = TransactionId(a.streamId, a.sync.writerState!.ownHead.lastSeq + 1);
      final tx = SyncTransaction(
        streamId: a.streamId,
        seq: txId.seq,
        hlcKey: a.hlc.now().toKey(),
        parents: [TransactionId(a.streamId, txId.seq - 1)],
        changes: [
          CreateBlockChange(blockId: 'page-pending', type: 'page', parentId: null, orderKey: 'z'),
          CreateBlockChange(
            blockId: 'block-pending',
            type: 'paragraph',
            parentId: 'page-pending',
            orderKey: 'n',
            content: [
              {'type': 'blob', ...reference.toJson()},
            ],
          ),
        ],
      );
      final exactBytes = const SyncTransactionCodec().encode(tx);
      a.sync.writerState!.beginPublication(
        transaction: tx,
        exactBytes: exactBytes,
        affectedBlockIds: ['page-pending', 'block-pending'],
        requiredBlobs: [RequiredBlob(reference: reference, sourcePath: source.path)],
      );

      for (final mode in ['missing', 'changed']) {
        if (mode == 'missing') {
          await source.delete();
        } else {
          await source.writeAsBytes([255, ...payload], flush: true);
        }
        await deviceA!.dispose();
        deviceA = null;

        deviceA = await bindA(registries: registries, vault: vault);
        final restarted = deviceA!;
        expect(restarted.sync.status.value, VaultRuntimeStatus.error);
        expect(restarted.sync.recoveryPending.value, isTrue, reason: '$mode source must keep the publication recovery-pending');
        expect(restarted.sync.recoveryError.value, contains(reference.hash));

        final reopened = WriterStateStore.open(WriterStateStore.stateFilePathFor(vault.root.path));
        final pending = reopened.pendingPublications();
        expect(pending, hasLength(1));
        expect(pending.single.stage, PublicationStage.recorded);
        expect(pending.single.requiredBlobs.single.sourcePath, source.path);
        expect(pending.single.txBytes, exactBytes, reason: 'recovery must never rewrite or substitute the exact transaction bytes');
        reopened.close();
        final ownStreamId = StreamId(userA, dev1);
        final activeFile = File(activeSegmentPath(vault.syncRoot, ownStreamId, 'seg-0001'));
        expect(activeFile.existsSync(), isTrue);
        final activeBytes = await activeFile.readAsBytes();
        expect(activeBytes, isNot(contains(exactBytes)), reason: 'the journal must never receive the transaction before its blob object');
      }

      await deviceA!.dispose();
      deviceA = null;
      await source.writeAsBytes(payload, flush: true);
      deviceA = await bindA(registries: registries, vault: vault);
      expect(deviceA!.sync.status.value, VaultRuntimeStatus.ready, reason: deviceA!.sync.recoveryError.value);
      expect(deviceA!.sync.recoveryPending.value, isFalse);
      expect(deviceA!.sync.writerState!.pendingPublications(), isEmpty);
      expect(deviceA!.sync.mergeState.blocks.containsKey('block-pending'), isTrue);
      expect(await BlobStore(syncRoot: vault.syncRoot).hasObject(reference.hash), isTrue);
    });
  });

  group('rotation crash windows —', () {
    for (final crashPoint in _RotationCrashPoint.values) {
      test('recovery completes an interrupted rotation at ${crashPoint.name} and continues in the next segment', () async {
        final registries = await buildRegistries();
        final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
        final publisher = _CrashingRotationPublisher(crashPoint);
        deviceA = await bindA(registries: registries, vault: vault, publisher: publisher, rotationThreshold: 2048);
        final a = deviceA!;
        final welcome = await welcomePageId(a);
        final blockId = await welcomeBlockId(a.sync);

        var crashed = false;
        for (var i = 1; i <= 30 && !crashed; i++) {
          try {
            await saveContentEdit(a, blockId, 'CRASH-ROTATION-${'x' * 220} v$i');
          } on _SimulatedRotationCrash {
            crashed = true;
          }
        }
        expect(crashed, isTrue, reason: 'the rotation threshold must have been crossed');
        final lastSeqBeforeCrash = a.sync.writerState!.ownHead.lastSeq;
        expect(welcome, isNotEmpty);
        await a.dispose();
        deviceA = null;

        final streamDir = Directory(p.join(vault.syncRoot, 'streams', StreamId(userA, dev1).canonical));
        final sealed = File(p.join(streamDir.path, sealedSegmentFileName('seg-0001')));
        final active = File(p.join(streamDir.path, activeSegmentFileName('seg-0001')));
        expect(await sealed.exists(), isTrue);
        expect(await active.exists(), crashPoint == _RotationCrashPoint.afterFinalize);
        final midStore = WriterStateStore.open(WriterStateStore.stateFilePathFor(vault.root.path));
        expect(midStore.ownHead.activeSegmentId, 'seg-0001', reason: 'crash happened before writer state advanced to seg-0002');
        expect(midStore.activeSegmentEntries(), isNotEmpty);
        midStore.close();

        deviceA = await bindA(registries: registries, vault: vault, rotationThreshold: 2048);
        final restarted = deviceA!;
        expect(restarted.sync.status.value, VaultRuntimeStatus.ready, reason: restarted.sync.recoveryError.value);
        expect(restarted.sync.historyCoverageGap.value, isEmpty);
        final head = restarted.sync.writerState!.ownHead;
        expect(head.activeSegmentId, 'seg-0002');
        expect(head.activeFirstSeq, lastSeqBeforeCrash + 1);
        expect(restarted.sync.writerState!.activeSegmentEntries(), isEmpty);
        expect(await active.exists(), isFalse, reason: 'the superseded active twin must be gone after rotation recovery');

        await saveContentEdit(restarted, blockId, 'AFTER-ROTATION-RECOVERY');
        final nextBytes = await File(p.join(streamDir.path, activeSegmentFileName('seg-0002'))).readAsBytes();
        expect(nextBytes, isNot(contains(utf8.encode('CRASH-ROTATION'))), reason: 'the new active segment must not re-include the sealed prefix');

        final vaultB = await createVault(tempDir, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
        await copyStreams(vault.syncRoot, vaultB.syncRoot);
        deviceB = await RuntimeTestDevice.bind(
          vaultB.root,
          user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
          privateKey: registries.ownerKeys.privateKeyBase64Url,
          device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
          ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        );
        await deviceB!.sync.runSyncRound();
        expect(deviceB!.sync.historyCoverageGap.value, isEmpty);
        expect(deviceB!.sync.mergeState.appliedStreamHead(StreamId(userA, dev1).canonical), restarted.sync.writerState!.ownHead.lastSeq);
      });
    }

    test('a sealed twin that contradicts the durable active entries is never swept or advanced', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final publisher = _CrashingRotationPublisher(_RotationCrashPoint.afterActiveDelete);
      deviceA = await bindA(registries: registries, vault: vault, publisher: publisher, rotationThreshold: 2048);
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      for (var i = 1; i <= 30; i++) {
        try {
          await saveContentEdit(a, blockId, 'FORK-GUARD-${'y' * 220} v$i');
        } on _SimulatedRotationCrash {
          break;
        }
      }
      await a.dispose();
      deviceA = null;

      // Replace the sealed file with a validly signed twin of the SAME seq
      // range but different content (rewritten last transaction).
      final streamId = StreamId(userA, dev1);
      final streamDir = Directory(p.join(vault.syncRoot, 'streams', streamId.canonical));
      final sealed = File(p.join(streamDir.path, sealedSegmentFileName('seg-0001')));
      final store = WriterStateStore.open(WriterStateStore.stateFilePathFor(vault.root.path));
      final entries = store.activeSegmentEntries();
      store.close();
      final forged = SegmentOwnerWriter(streamId: streamId, segmentId: 'seg-0001', privateKeyBase64Url: registries.ownerKeys.privateKeyBase64Url, crypto: CryptoServiceImpl());
      for (var i = 0; i < entries.length - 1; i++) {
        await forged.append(const SyncTransactionCodec().decode(entries[i].txBytes));
      }
      final last = const SyncTransactionCodec().decode(entries.last.txBytes);
      await forged.append(SyncTransaction(streamId: last.streamId, seq: last.seq, hlcKey: '9999-0000-a1b2c3d4', parents: last.parents, changes: last.changes));
      await sealed.writeAsBytes(await forged.finalize(), flush: true);

      deviceA = await bindA(registries: registries, vault: vault, rotationThreshold: 2048);
      expect(deviceA!.sync.writerState!.ownHead.activeSegmentId, 'seg-0001', reason: 'a contradicting sealed file must not complete the rotation');
    });
  });

  group('remote affected pages —', () {
    test('a remote edit adopts only the edited page; a cross-page move adopts both source and destination', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(tempDir, 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(tempDir, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      deviceA = await bindA(registries: registries, vault: vaultA);
      final a = deviceA!;
      final welcome = await welcomePageId(a);
      final second = (await a.sync.createPage(title: 'second')).pageId;
      final third = (await a.sync.createPage(title: 'third')).pageId;
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);

      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
        syncDebounce: const Duration(hours: 1),
      );
      final b = deviceB!;
      await settleSync(b);
      await b.pageSystem.loadPage(welcome);
      await b.pageSystem.loadPage(second);
      await b.pageSystem.loadPage(third);

      final remoteChanges = <VaultChangesEvent>[];
      final sub = b.sync.changes.listen(remoteChanges.add);
      addTearDown(sub.cancel);

      // 1. Edit ONLY the welcome page on A.
      final welcomeEntity = b.pageSystem.openPages[welcome]!;
      final secondEntity = b.pageSystem.openPages[second]!;
      final thirdEntity = b.pageSystem.openPages[third]!;
      final welcomeBlock = await welcomeBlockId(a.sync);
      await saveContentEdit(a, welcomeBlock, 'ONLY-WELCOME-EDITED');
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      await b.sync.runSyncRound();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(remoteChanges.last.affectedPageIds, {welcome});
      expect(identical(b.pageSystem.openPages[welcome], welcomeEntity), isFalse, reason: 'the edited page adopts the synced revision');
      expect(identical(b.pageSystem.openPages[second], secondEntity), isTrue, reason: 'an unrelated open page must not be rebuilt/adopted');
      expect(identical(b.pageSystem.openPages[third], thirdEntity), isTrue);

      // 2. Move a block from welcome (source) to second (destination).
      remoteChanges.clear();
      final welcomeBeforeMove = b.pageSystem.openPages[welcome]!;
      final secondBeforeMove = b.pageSystem.openPages[second]!;
      final base = a.sync.captureBase(welcomeBlock);
      final moveTxId = TransactionId(a.streamId, a.sync.writerState!.ownHead.lastSeq + 1);
      await a.sync.publishSave(
        changes: [PlacementChange(blockId: welcomeBlock, parentId: second, orderKey: 'n', base: base.baseFor('placement'), version: ValueVersionId(moveTxId, 0))],
        affectedBlockIds: [welcomeBlock],
      );
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      await b.sync.runSyncRound();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(remoteChanges.last.affectedPageIds, {welcome, second});
      expect(identical(b.pageSystem.openPages[welcome], welcomeBeforeMove), isFalse);
      expect(identical(b.pageSystem.openPages[second], secondBeforeMove), isFalse);
      expect(identical(b.pageSystem.openPages[third], thirdEntity), isTrue);
    });

    test('a page deleted during a coverage gap is reported in removedPageIds and its clean open page closes on gap heal', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(tempDir, 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(tempDir, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      deviceA = await bindA(registries: registries, vault: vaultA);
      final a = deviceA!;
      final doomed = (await a.sync.createPage(title: 'doomed')).pageId;
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);

      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
        syncDebounce: const Duration(hours: 1),
      );
      final b = deviceB!;
      await settleSync(b);
      final welcomeBlockA = await welcomeBlockId(a.sync);
      for (var i = 1; i <= 4; i++) {
        await saveContentEdit(a, welcomeBlockA, 'GAP-BASE-v$i');
      }
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      await b.sync.runSyncRound();
      await b.pageSystem.loadPage(doomed);
      expect(b.pageSystem.openPages.containsKey(doomed), isTrue);

      // Replace B's local copy of A's stream with a partial sealed prefix so
      // B restarts with a coverage gap against its cached frontier.
      await b.dispose();
      deviceB = null;
      final streamId = StreamId(userA, dev1);
      final bStreamDir = Directory(p.join(vaultB.syncRoot, 'streams', streamId.canonical));
      final activeFile = File(p.join(bStreamDir.path, activeSegmentFileName('seg-0001')));
      final read = await const SegmentCodec().readAndVerify(
        await activeFile.readAsBytes(),
        SegmentReadRequest(streamId: streamId, segmentId: 'seg-0001', publicKeyBase64Url: registries.ownerKeys.publicKeyBase64Url, sealedFile: false),
        CryptoServiceImpl(),
      );
      final full = switch (read) {
        SegmentReadValid(:final segment) => segment,
        SegmentReadInvalid(:final rejection) => throw StateError('verify failed: $rejection'),
      };
      final partialWriter = SegmentOwnerWriter(
        streamId: streamId,
        segmentId: 'seg-0001',
        privateKeyBase64Url: registries.ownerKeys.privateKeyBase64Url,
        crypto: CryptoServiceImpl(),
      );
      for (final tx in full.transactions.where((tx) => tx.seq <= 2)) {
        await partialWriter.append(tx);
      }
      await bStreamDir.delete(recursive: true);
      await bStreamDir.create(recursive: true);
      await File(p.join(bStreamDir.path, sealedSegmentFileName('seg-0001'))).writeAsBytes(await partialWriter.finalize(), flush: true);

      deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
        syncDebounce: const Duration(hours: 1),
      );
      final restarted = deviceB!;
      expect(restarted.sync.historyCoverageGap.value, isNotEmpty);
      final cleanPage = await restarted.pageSystem.loadPage(doomed);
      expect(cleanPage, isNotNull);
      expect(restarted.persistence.saveStateOf(doomed).value.state, PageSaveState.clean);

      // While B is gapped, A deletes the page.
      final doomedBase = a.sync.captureBase(doomed);
      final deleteTxId = TransactionId(a.streamId, a.sync.writerState!.ownHead.lastSeq + 1);
      await a.sync.publishSave(
        changes: [DeleteBlocksChange(blockId: doomed, base: doomedBase.baseFor('placement'), version: ValueVersionId(deleteTxId, 0))],
        affectedBlockIds: [doomed],
      );
      final remoteChanges = <VaultChangesEvent>[];
      final sub = restarted.sync.changes.listen(remoteChanges.add);
      addTearDown(sub.cancel);

      await copyStreams(vaultA.syncRoot, vaultB.syncRoot);
      await restarted.sync.runSyncRound();
      await waitForCondition(() => restarted.sync.historyCoverageGap.value.isEmpty, what: 'coverage gap to heal');

      expect(remoteChanges.last.removedPageIds, contains(doomed));
      expect(restarted.pageSystem.openPages.containsKey(doomed), isFalse, reason: 'the clean open page retired during the gap must close');
    });
  });

  group('reviewer hardening —', () {
    test('a malformed blob inline refuses a live save before advancing own head or writing the outbox', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      deviceA = await bindA(registries: registries, vault: vault);
      final a = deviceA!;
      final store = a.sync.writerState!;
      final seqBefore = store.ownHead.lastSeq;
      final entriesBefore = store.activeSegmentEntries().length;

      await expectLater(
        a.sync.publishSave(
          changes: [
            CreateBlockChange(blockId: 'bad-page', type: 'page', parentId: null, orderKey: 'z'),
            CreateBlockChange(
              blockId: 'bad-block',
              type: 'paragraph',
              parentId: 'bad-page',
              orderKey: 'n',
              content: [
                {'type': 'blob', 'algorithm': 'sha256', 'hash': 'not-a-hash', 'size': 10},
                {'type': 'blob', 'algorithm': 'sha256', 'hash': 'ab' * 32, 'size': -1},
              ],
            ),
          ],
          affectedBlockIds: const ['bad-page', 'bad-block'],
        ),
        throwsA(isA<BlobReferenceDefectException>()),
      );

      expect(store.ownHead.lastSeq, seqBefore);
      expect(store.pendingPublications(), isEmpty);
      expect(store.activeSegmentEntries(), hasLength(entriesBefore));
    });

    test('a live save with a missing or changed blob source recovers once the exact source is available', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      deviceA = await bindA(registries: registries, vault: vault);

      final source = File(p.join(tempDir.path, 'late-source.bin'));
      final publishedHashes = <String>[];

      for (final mode in ['missing', 'changed']) {
        final payload = [11, 22, 33, mode == 'missing' ? 44 : 55];
        final reference = BlobReference(algorithm: 'sha256', hash: sha256.convert(payload).toString(), size: payload.length);
        publishedHashes.add(reference.hash);
        if (mode == 'changed') await source.writeAsBytes([0, ...payload], flush: true);
        final live = deviceA!.sync;
        final seqBefore = live.writerState!.ownHead.lastSeq + 1;
        await expectLater(
          live.publishSave(
            changes: [
              CreateBlockChange(blockId: 'late-page-$mode', type: 'page', parentId: null, orderKey: 'z$mode'),
              CreateBlockChange(
                blockId: 'late-block-$mode',
                type: 'paragraph',
                parentId: 'late-page-$mode',
                orderKey: 'n',
                content: [
                  {'type': 'blob', ...reference.toJson()},
                ],
              ),
            ],
            affectedBlockIds: ['late-page-$mode', 'late-block-$mode'],
            requiredBlobs: [RequiredBlob(reference: reference, sourcePath: source.path)],
          ),
          throwsA(isA<BlobPublicationException>()),
        );
        expect(live.writerState!.pendingPublications().single.seq, seqBefore);
        await deviceA!.dispose();
        deviceA = null;

        // The exact source appears (or its staged bytes are restored) before restart.
        await source.writeAsBytes(payload, flush: true);
        deviceA = await bindA(registries: registries, vault: vault);
        expect(deviceA!.sync.status.value, VaultRuntimeStatus.ready, reason: '$mode source recovery failed: ${deviceA!.sync.recoveryError.value}');
        expect(deviceA!.sync.writerState!.pendingPublications(), isEmpty);
        expect(deviceA!.sync.mergeState.blocks.containsKey('late-block-$mode'), isTrue);
      }
      final blobStore = BlobStore(syncRoot: vault.syncRoot);
      for (final hash in publishedHashes) {
        expect(await blobStore.hasObject(hash), isTrue);
      }
    });

    test('an empty active_entries set during rotation recovery leaves files untouched without a generic bind failure', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final publisher = _CrashingRotationPublisher(_RotationCrashPoint.afterActiveDelete);
      deviceA = await bindA(registries: registries, vault: vault, publisher: publisher, rotationThreshold: 2048);
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      var crashed = false;
      for (var i = 1; i <= 30 && !crashed; i++) {
        try {
          await saveContentEdit(a, blockId, 'EMPTY-ENTRIES-${'z' * 220} v$i');
        } on _SimulatedRotationCrash {
          crashed = true;
        }
      }
      expect(crashed, isTrue);
      await a.dispose();
      deviceA = null;

      final statePath = WriterStateStore.stateFilePathFor(vault.root.path);
      final raw = sqlite3.open(statePath)..execute('DELETE FROM active_entries');
      raw.close();
      final streamDir = Directory(p.join(vault.syncRoot, 'streams', StreamId(userA, dev1).canonical));
      final sealed = File(p.join(streamDir.path, sealedSegmentFileName('seg-0001')));
      final sealedBefore = await sealed.readAsBytes();

      deviceA = await bindA(registries: registries, vault: vault, rotationThreshold: 2048);
      expect(deviceA!.sync.status.value, VaultRuntimeStatus.ready, reason: deviceA!.sync.recoveryError.value);
      expect(deviceA!.sync.writerState!.ownHead.activeSegmentId, 'seg-0001');
      expect(await sealed.readAsBytes(), sealedBefore, reason: 'rotation recovery must not overwrite a sealed file when reconstruction is unavailable');
    });

    test('a divergent active twin after finalize is preserved and rotation does not advance', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final publisher = _CrashingRotationPublisher(_RotationCrashPoint.afterFinalize);
      deviceA = await bindA(registries: registries, vault: vault, publisher: publisher, rotationThreshold: 2048);
      final a = deviceA!;
      final blockId = await welcomeBlockId(a.sync);
      var crashed = false;
      for (var i = 1; i <= 30 && !crashed; i++) {
        try {
          await saveContentEdit(a, blockId, 'DIVERGENT-TWIN-${'w' * 220} v$i');
        } on _SimulatedRotationCrash {
          crashed = true;
        }
      }
      expect(crashed, isTrue);
      await a.dispose();
      deviceA = null;

      final streamId = StreamId(userA, dev1);
      final streamDir = Directory(p.join(vault.syncRoot, 'streams', streamId.canonical));
      final active = File(p.join(streamDir.path, activeSegmentFileName('seg-0001')));
      final sealed = File(p.join(streamDir.path, sealedSegmentFileName('seg-0001')));
      final store = WriterStateStore.open(WriterStateStore.stateFilePathFor(vault.root.path));
      final entries = store.activeSegmentEntries();
      store.close();
      final rival = SegmentOwnerWriter(streamId: streamId, segmentId: 'seg-0001', privateKeyBase64Url: registries.ownerKeys.privateKeyBase64Url, crypto: CryptoServiceImpl());
      for (var i = 0; i < entries.length - 1; i++) {
        await rival.append(const SyncTransactionCodec().decode(entries[i].txBytes));
      }
      final last = const SyncTransactionCodec().decode(entries.last.txBytes);
      await rival.append(SyncTransaction(streamId: last.streamId, seq: last.seq, hlcKey: '8888-0000-a1b2c3d4', parents: last.parents, changes: last.changes));
      final rivalBytes = await rival.resealActive();
      await active.writeAsBytes(rivalBytes, flush: true);
      final sealedBefore = await sealed.readAsBytes();

      deviceA = await bindA(registries: registries, vault: vault, rotationThreshold: 2048);
      expect(deviceA!.sync.writerState!.ownHead.activeSegmentId, 'seg-0001');
      expect(await active.exists(), isTrue);
      expect(await active.readAsBytes(), rivalBytes);
      expect(await sealed.readAsBytes(), sealedBefore);
    });

    test('unusable writer-state rows at bind surface the explicit writer-state recovery instead of a generic bind failure', () async {
      final registries = await buildRegistries();
      final vault = await createVault(tempDir, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      deviceA = await bindA(registries: registries, vault: vault);
      final a = deviceA!;
      final tx = SyncTransaction(streamId: a.streamId, seq: 2, hlcKey: '1002-0-a1b2c3d4', parents: [TransactionId(a.streamId, 1)]);
      a.sync.writerState!.beginPublication(transaction: tx, exactBytes: const SyncTransactionCodec().encode(tx), affectedBlockIds: const ['b1']);
      await a.dispose();
      deviceA = null;

      final statePath = WriterStateStore.stateFilePathFor(vault.root.path);
      final raw = sqlite3.open(statePath)..execute("UPDATE outbox SET required_blobs = '{broken-json' WHERE seq = 2");
      raw.close();

      deviceA = await bindA(registries: registries, vault: vault);
      expect(deviceA!.sync.status.value, VaultRuntimeStatus.error);
      expect(deviceA!.sync.writerStateRecoveryRequired.value, isTrue, reason: 'writer-state corruption must route to the explicit identity recovery, not a generic error');
    });
  });
}
