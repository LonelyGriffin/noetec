// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/storage_engine/vault_writer.dart';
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

  String welcomeId(Stage7Device dev) => dev.sync.listPages().singleWhere((page) => page.rootProps['title'] == 'welcome').pageId;

  String sourceText(Stage7Device dev, String pageId) {
    final page = dev.sync.readPage(pageId)!;
    return page.blocks.expand((block) => block.segments ?? const <InlineValue>[]).map((inline) => inline.fields['text'] ?? '').join();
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

  group('stage 7 — journal-only save pipeline —', () {
    test('fresh vault: welcome exists as a signed transaction and readable domain page, with no page files', () async {
      device = await bindFresh();
      final dev = device!;
      expect(dev.sync.status.value, SyncV3Status.ready, reason: 'recoveryError=${dev.sync.recoveryError.value} failures=${dev.sync.lastFailures.value}');

      final streamDir = Directory(p.join(dev.syncRootPath, 'streams', dev.streamId.canonical));
      final activeFiles = streamDir.listSync().whereType<File>().where((file) => file.path.endsWith('.active.jsonl')).toList();
      final lastTx = await verifySegment(activeFiles.single, dev.streamId, 1);
      expect(lastTx.changes, hasLength(2));
      expect(lastTx.changes.first, isA<CreateBlockChange>());
      expect(sourceText(dev, welcomeId(dev)), contains('Welcome to Noetec'));
      expect(Directory(p.join(dev.vaultRootPath, 'pages')).existsSync(), isFalse);
      expect(File(WriterStateStore.stateFilePathFor(dev.vaultRootPath)).existsSync(), isTrue);
      expect(File(p.join(dev.vaultRootPath, '.noetec', 'cache', 'index.sqlite')).existsSync(), isTrue);
    });

    test('cross-page saveAll is one vault-wide transaction with only changed fields', () async {
      device = await bindFresh();
      final dev = device!;
      final welcome = welcomeId(dev);
      await dev.pageSystem.loadPage(welcome);
      final created = await dev.sync.createPage(title: 'second');
      final second = await dev.pageSystem.loadPage(created.pageId);
      final welcomeBlock = dev.pageSystem.openPages[welcome]!.rootBlocks.single as TextBlockEntity;
      final secondBlock = second.rootBlocks.single as TextBlockEntity;

      await typeInBlock(dev, welcome, welcomeBlock.id, ' EDIT-A');
      await typeInBlock(dev, second.id, secondBlock.id, 'EDIT-B');
      final seqBefore = dev.sync.writerState!.ownHead.lastSeq;
      await dev.persistence.saveAll();

      expect(dev.sync.writerState!.ownHead.lastSeq, seqBefore + 1);
      expect(dev.sync.writerState!.pendingPublications(), isEmpty);
      expect(dev.persistence.saveStateOf(welcome).value.state, PageSaveState.clean);
      expect(dev.persistence.saveStateOf(second.id).value.state, PageSaveState.clean);
      final lastTx = const SyncTransactionCodec().decode(dev.sync.writerState!.activeSegmentEntries().last.txBytes);
      expect(lastTx.changes, hasLength(2));
      expect(lastTx.changes.map((change) => change.blockId).toSet(), {welcomeBlock.id, secondBlock.id});
      expect(sourceText(dev, welcome), contains('EDIT-A'));
      expect(sourceText(dev, created.pageId), contains('EDIT-B'));
    });

    test('crash after journal before merge recovers after restart and repairs a torn active file', () async {
      device = await bindFresh();
      final dev = device!;
      final welcome = welcomeId(dev);
      await dev.pageSystem.loadPage(welcome);
      final block = dev.pageSystem.openPages[welcome]!.rootBlocks.single as TextBlockEntity;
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
      store.beginPublication(transaction: tx, exactBytes: const SyncTransactionCodec().encode(tx), affectedBlockIds: [block.id]);
      final published = await OwnerJournalWriter(store: store, crypto: CryptoServiceImpl(), privateKeyBase64Url: ownerKey, streamId: streamId).appendAndPublish(tx);
      store.markJournalPublished(tx.seq, headContentHash: published.contentHash, coveredBytes: published.coveredBytes);
      expect(store.pendingPublications(), hasLength(1));

      final activePath = activeSegmentPath(dev.syncRootPath, streamId, store.ownHead.activeSegmentId);
      final file = File(activePath);
      final fullBytes = await file.readAsBytes();
      await file.writeAsBytes(fullBytes.sublist(0, fullBytes.length ~/ 2), flush: true);

      await dev.dispose();
      device = null;
      device = await bindFresh();
      final restarted = device!;
      expect(restarted.sync.status.value, SyncV3Status.ready, reason: restarted.sync.recoveryError.value);
      expect(restarted.sync.recoveryPending.value, isFalse);
      expect(restarted.sync.writerState!.pendingPublications(), isEmpty);
      expect(sourceText(restarted, welcome), contains('recovered-by-journal'));
      final activeFiles = Directory(
        p.join(restarted.syncRootPath, 'streams', restarted.streamId.canonical),
      ).listSync().whereType<File>().where((file) => file.path.endsWith('.active.jsonl')).toList();
      await verifySegment(activeFiles.single, restarted.streamId, 2);
    });
  });
}
