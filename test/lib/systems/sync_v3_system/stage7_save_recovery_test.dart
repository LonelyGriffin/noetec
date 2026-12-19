// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Stage-7 critical test 1: the end-to-end save pipeline and crash recovery.
// Real vault directory, real writer state / segments / merge / projections /
// codec / index; editor actions drive the real editor subsystem and the real
// PersistenceSystem branch WAL. Scenarios:
//  - a fresh vault gets its welcome page as a SIGNED JOURNAL transaction
//    (never an authoritative direct file write);
//  - cross-page saveAll is ONE vault-wide transaction, and only really
//    changed fields enter the journal;
//  - a crash after the journal but before the JSON projections is recovery
//    pending and completes automatically after a restart, even when the
//    active segment file was left torn.

// ignore: depend_on_referenced_packages
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/page_v4_file_name.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/sync_v3_system/owner_journal.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_system.dart';
import 'package:path/path.dart' as p;

import 'stage7_harness.dart';

void main() {
  late Directory tempDir;
  Stage7Device? device;

  const userId = '11111111-2222-3333-4444-555555555555';
  const deviceId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';

  late String ownerKey;
  late String ownerPublicKey;

  Future<Stage7Device> bindFresh() {
    return Stage7Device.bind(
      Directory(p.join(tempDir.path, 'vault')),
      isVaultCreation: true,
      user: UserIdentity(userId: userId, name: 'Owner', publicKey: ownerPublicKey),
      privateKey: ownerKey,
      device: DeviceIdentity(uuid: deviceId, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: ownerPublicKey,
    );
  }

  Future<SyncTransaction> verifySegment(File file, StreamId streamId, int expectedTransactions) async {
    final discovered = const SyncDiscovery().classifyFile(p.basename(file.path));
    final result = await const SegmentCodec().readAndVerify(
      await file.readAsBytes(),
      SegmentReadRequest(streamId: streamId, segmentId: discovered!.segmentId, publicKeyBase64Url: ownerPublicKey, sealedFile: !discovered.isActive),
      CryptoServiceImpl(),
    );
    switch (result) {
      case SegmentReadValid(:final segment):
        expect(segment.transactions, hasLength(expectedTransactions));
        return segment.transactions.last;
      case SegmentReadInvalid(:final rejection):
        throw StateError('segment failed verification: $rejection');
    }
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-stage7-save-');
    final keys = await CryptoServiceImpl().deriveIdentityKeyPair(List.filled(32, 7));
    ownerKey = keys.privateKeyBase64Url;
    ownerPublicKey = keys.publicKeyBase64Url;
  });

  tearDown(() async {
    await device?.dispose();
    device = null;
    await tempDir.delete(recursive: true);
  });

  Future<({String pageId, String relativePath})> welcomePage(Stage7Device dev) async {
    final pagesDir = Directory(p.join(dev.vaultRootPath, 'pages'));
    await for (final entity in pagesDir.list()) {
      if (entity is File) {
        final parsed = PageV4FileName.parse(p.basename(entity.path));
        if (parsed != null && parsed.title == 'welcome') {
          final page = await dev.pageSystem.loadPage(p.posix.join('pages', p.basename(entity.path)));
          return (pageId: page.id, relativePath: page.relativePath);
        }
      }
    }
    throw StateError('no welcome projection');
  }

  Future<void> typeInBlock(Stage7Device dev, String pageId, String blockId, String text) async {
    final page = dev.pageSystem.openPages[pageId]!;
    final block = page.getBlockById(blockId) as TextBlockEntity;
    dev.pageSystem.activePageId.value = pageId;
    page.selection.value = SingleCursorSelectionEntity(
      cursorPos: CursorPositionInTextBlock(blockId: blockId, segmentIndex: 0, offset: block.computeAllSegmentsText().length),
    );
    dev.pageSystem.editing.insertText(block.computeAllSegmentsText().length, text);
  }

  File projectionFile(Stage7Device dev, String relativePath) => File(p.normalize(p.joinAll([dev.vaultRootPath, ...p.posix.split(relativePath)])));

  group('stage 7 — save pipeline over the real composition —', () {
    test('fresh vault: welcome page exists only as a signed journal transaction + derived projection; writer state and sync layout exist', () async {
      device = await bindFresh();
      final dev = device!;
      expect(dev.sync.status.value, SyncV3Status.ready, reason: 'recoveryError=${dev.sync.recoveryError.value} failures=${dev.sync.lastFailures.value}');

      // Signed journal transaction, not an authoritative direct write.
      final streamDir = Directory(p.join(dev.syncRootPath, 'streams', dev.streamId.canonical));
      final activeFiles = streamDir.listSync().whereType<File>().where((f) => f.path.endsWith('.active.jsonl')).toList();
      expect(activeFiles, hasLength(1));
      final lastTx = await verifySegment(activeFiles.single, dev.streamId, 1);
      expect(lastTx.changes, hasLength(2));
      expect(lastTx.changes.first, isA<CreateBlockChange>());

      // Derived projection in the canonical name; no Markdown anywhere.
      final (pageId: _, relativePath: welcomePath) = await welcomePage(dev);
      expect(welcomePath, startsWith('pages/welcome.'));
      expect(welcomePath, endsWith(PageV4FileName.extension));
      expect(File(p.join(dev.vaultRootPath, 'pages', 'welcome.md')).existsSync(), isFalse);

      // Irreplaceable local state + rebuildable index + contract layout.
      expect(File(WriterStateStore.stateFilePathFor(dev.vaultRootPath)).existsSync(), isTrue);
      expect(File(p.join(dev.vaultRootPath, '.noetec', 'cache', 'index.sqlite')).existsSync(), isTrue);
      expect(Directory(p.join(dev.syncRootPath, 'blobs', 'sha256')).existsSync(), isTrue);
    });

    test('cross-page saveAll is ONE vault-wide transaction with only really changed fields; pages end clean', () async {
      device = await bindFresh();
      final dev = device!;

      final (pageId: welcomeId, relativePath: welcomePath) = await welcomePage(dev);
      final created = await dev.sync.createPage(title: 'second');
      final second = await dev.pageSystem.loadPage(created.relativePath);

      final welcomeBlock = dev.pageSystem.openPages[welcomeId]!.rootBlocks.single as TextBlockEntity;
      final secondBlock = second.rootBlocks.single as TextBlockEntity;

      await typeInBlock(dev, welcomeId, welcomeBlock.id, ' EDIT-A');
      await typeInBlock(dev, second.id, secondBlock.id, 'EDIT-B');

      expect(dev.persistence.saveStateOf(welcomeId).value.state, PageSaveState.dirty);
      expect(dev.persistence.saveStateOf(second.id).value.state, PageSaveState.dirty);

      final seqBefore = dev.sync.writerState!.ownHead.lastSeq;
      await dev.persistence.saveAll();

      // One transaction total (not one per page), fully completed.
      expect(dev.sync.writerState!.ownHead.lastSeq, seqBefore + 1);
      expect(dev.sync.writerState!.pendingPublications(), isEmpty);
      expect(dev.persistence.saveStateOf(welcomeId).value.state, PageSaveState.clean);
      expect(dev.persistence.saveStateOf(second.id).value.state, PageSaveState.clean);

      // Only the two content fields changed: exactly two field changes, each
      // on its own block.
      final entries = dev.sync.writerState!.activeSegmentEntries();
      final lastTx = const SyncTransactionCodec().decode(entries.last.txBytes);
      expect(lastTx.changes, hasLength(2));
      for (final change in lastTx.changes) {
        expect(change, isA<FieldValueChange>());
        expect((change as FieldValueChange).field, 'content');
      }
      expect(lastTx.changes.map((change) => change.blockId).toSet(), {welcomeBlock.id, secondBlock.id});

      // Both projections carry the edits (derived from the same merge-state).
      expect(await projectionFile(dev, welcomePath).readAsString(), contains('EDIT-A'));
      expect(await projectionFile(dev, second.relativePath).readAsString(), contains('EDIT-B'));
    });

    test('crash after the journal but before the JSON projections: recovery pending, then automatic completion after restart (even with a torn active file)', () async {
      device = await bindFresh();
      final dev = device!;

      final (pageId: welcomeId, relativePath: welcomePath) = await welcomePage(dev);
      final block = dev.pageSystem.openPages[welcomeId]!.rootBlocks.single as TextBlockEntity;

      // Simulate the crash: drive the REAL stage APIs to the journal stage
      // and stop — exactly the durable state a crash would leave.
      final store = dev.sync.writerState!;
      final streamId = dev.streamId;
      final head = store.ownHead;
      final txId = TransactionId(streamId, head.lastSeq + 1);
      final base = dev.sync.captureBase(block.id);
      final changes = SaveTransactionBuilder().buildChanges(
        txId: txId,
        base: [base],
        current: [
          BlockSaveState(
            blockId: block.id,
            type: 'paragraph',
            content: const [
              {'type': 'text', 'text': 'recovered-by-journal'},
            ],
            parentId: base.parentId,
            orderKey: base.orderKey,
          ),
        ],
      );
      final tx = SyncTransaction(streamId: streamId, seq: txId.seq, hlcKey: dev.hlc.now().toKey(), parents: [TransactionId(streamId, head.lastSeq)], changes: changes);
      final exactBytes = const SyncTransactionCodec().encode(tx);
      store.beginPublication(transaction: tx, exactBytes: exactBytes, affectedBlockIds: [block.id]);
      final journal = OwnerJournalWriter(store: store, crypto: CryptoServiceImpl(), privateKeyBase64Url: ownerKey, streamId: streamId);
      final published = await journal.appendAndPublish(tx);
      store.markJournalPublished(tx.seq, headContentHash: published.contentHash, coveredBytes: published.coveredBytes);

      // The projection does NOT contain the edit yet (the crash point), and
      // the publication is recovery pending.
      expect(await projectionFile(dev, welcomePath).readAsString(), isNot(contains('recovered-by-journal')));
      expect(store.pendingPublications(), hasLength(1));

      // Tear the active segment file (partial write on top of the crash).
      final activePath = activeSegmentPath(dev.syncRootPath, streamId, store.ownHead.activeSegmentId);
      final file = File(activePath);
      final fullBytes = await file.readAsBytes();
      await file.writeAsBytes(fullBytes.sublist(0, fullBytes.length ~/ 2), flush: true);

      // Restart: a fresh runtime over the same vault.
      await dev.dispose();
      device = null;
      device = await bindFresh();
      final restarted = device!;

      // Recovery completed the exact stage chain; nothing is pending.
      expect(restarted.sync.status.value, SyncV3Status.ready, reason: 'recoveryError=${restarted.sync.recoveryError.value} failures=${restarted.sync.lastFailures.value}');
      expect(restarted.sync.recoveryPending.value, isFalse);
      expect(restarted.sync.writerState!.pendingPublications(), isEmpty);

      // The journal (authoritative) applied idempotently; the projection
      // completed; the torn file was repaired and still verifies.
      expect(await projectionFile(restarted, welcomePath).readAsString(), contains('recovered-by-journal'));
      final activeFiles = Directory(
        p.join(restarted.syncRootPath, 'streams', restarted.streamId.canonical),
      ).listSync().whereType<File>().where((f) => f.path.endsWith('.active.jsonl')).toList();
      expect(activeFiles, hasLength(1));
      await verifySegment(activeFiles.single, restarted.streamId, 2);
    });
  });
}
