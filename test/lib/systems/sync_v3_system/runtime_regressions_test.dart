// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Save/restart/merge regressions on the real production harness (real writer
// state, segments, merge, page materialization, index over real temp vaults):
// remote merge-state surviving a full restart without new sync bytes,
// completed saves clearing the durable branch WAL, deleted blocks staying
// deleted, edits made during an in-flight save staying dirty and durable,
// typed blocks and opaque inlines surviving unrelated text edits, retired
// page roots leaving the catalog, and cross-page moves refreshing both the
// source and destination pages.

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
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/journal_test_vault.dart' show buildRegistries, createVault, dev1, dev2, userA;
import '../../../helpers/vault_runtime_harness.dart';

void main() {
  late Directory tempDir;

  const userId = '11111111-2222-3333-4444-555555555555';
  const deviceId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';

  late String ownerKey;
  late String ownerPublicKey;

  RuntimeTestDevice? device;

  Future<RuntimeTestDevice> bind(Directory root, {String? transportTarget, SegmentPublisher? segmentPublisher, bool openIndex = true}) {
    return RuntimeTestDevice.bind(
      root,
      isVaultCreation: true,
      user: UserIdentity(userId: userId, name: 'Owner', publicKey: ownerPublicKey),
      privateKey: ownerKey,
      device: DeviceIdentity(uuid: deviceId, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: ownerPublicKey,
      transportTarget: transportTarget,
      segmentPublisher: segmentPublisher,
      openIndex: openIndex,
    );
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-runtime-regressions-');
    final keys = await CryptoServiceImpl().deriveIdentityKeyPair(List.filled(32, 7));
    ownerKey = keys.privateKeyBase64Url;
    ownerPublicKey = keys.publicKeyBase64Url;
  });

  tearDown(() async {
    await device?.dispose();
    device = null;
    await tempDir.delete(recursive: true);
  });

  String pageText(RuntimeTestDevice dev, String pageId) {
    final page = dev.pageSystem.openPages[pageId]!;
    return [
      for (final block in page.rootBlocks)
        if (block is TextBlockEntity) block.computeAllSegmentsText(),
    ].join('\n');
  }

  SyncTransaction lastPublishedTx(RuntimeTestDevice dev) => const SyncTransactionCodec().decode(dev.sync.writerState!.activeSegmentEntries().last.txBytes);

  group('save/restart/merge regressions —', () {
    test('remote merge-state survives a full restart with NO new sync bytes', () async {
      final registries = await buildRegistries();
      final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

      device = await RuntimeTestDevice.bind(
        vaultA.root,
        isVaultCreation: true,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultB.syncRoot,
      );
      final a = device!;

      // The shared folder delivers A's stream to B before B binds, so B edits
      // A's welcome page instead of inventing its own.
      await copyStreams(vaultA.syncRoot, vaultB.syncRoot, replaceExisting: false);

      final deviceB = await RuntimeTestDevice.bind(
        vaultB.root,
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: vaultA.syncRoot,
      );

      // B publishes new content; A accepts it in a real sync round.
      final blockIdB = await welcomeBlockId(deviceB.sync);
      await saveContentEdit(deviceB, blockIdB, 'REMOTE-CONTENT-FROM-B');
      final round = await a.sync.runSyncRound();
      expect(round!.failures, isEmpty);
      expect(await _pageText(a), contains('REMOTE-CONTENT-FROM-B'));
      final remoteTxCount = a.sync.mergeState.appliedStreamHead(StreamId(userId, dev2).canonical);
      expect(remoteTxCount, greaterThanOrEqualTo(1));

      // Positions were persisted into A's index during the round; A's own
      // stream only holds the welcome tx. The external file sync delivers
      // B's stream file into A's local `.sync` mirror (Dropbox-model), so
      // the restart sees the same bytes A already accepted.
      await copyStreams(vaultB.syncRoot, vaultA.syncRoot, replaceExisting: false);
      await deviceB.dispose();

      // FULL restart of A. The transport points at an EMPTY sync root: no
      // new bytes can arrive. Cached positions must protect (fork/stale)
      // WITHOUT filtering already-accepted history out of the materialized
      // merge-state.
      await a.dispose();
      device = null;
      final emptyPeer = Directory(p.join(tempDir.path, 'empty-peer'));
      device = await RuntimeTestDevice.bind(
        Directory(vaultA.root.path),
        user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
        privateKey: registries.ownerKeys.privateKeyBase64Url,
        device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
        ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
        transportTarget: emptyPeer.path,
      );
      final restarted = device!;

      expect(restarted.sync.status.value, VaultRuntimeStatus.ready);
      expect(
        restarted.sync.mergeState.appliedStreamHead(StreamId(userId, dev2).canonical),
        remoteTxCount,
        reason: 'the verified frontier survives without caching transaction history',
      );
      expect(await _pageText(restarted), contains('REMOTE-CONTENT-FROM-B'));
      // And A's own stream is still intact (no fork from the materialization).
      expect(restarted.sync.writerState!.ownHead.lastSeq, 1);
    });

    test('a fully completed save clears the durable branch WAL; a restart is clean', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final dev = device!;

      final page = await dev.pageSystem.loadPage(await welcomePageId(dev));
      final blockId = page.rootBlocks.single.id;
      await typeAtEnd(dev, page.id, blockId, ' SAVED-ONCE');

      await dev.persistence.saveAll();
      expect(dev.persistence.saveStateOf(page.id).value.state, PageSaveState.clean);
      final seqAfterSave = dev.sync.writerState!.ownHead.lastSeq;

      await dev.dispose();
      device = null;
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final restarted = device!;

      expect(restarted.sync.writerState!.loadBranches().records, isEmpty);
      final reopened = await restarted.pageSystem.loadPage(await welcomePageId(restarted));
      expect(restarted.persistence.saveStateOf(reopened.id).value.state, PageSaveState.clean);
      expect(pageText(restarted, reopened.id), contains('SAVED-ONCE'));

      // Nothing to save: the next saveAll is a no-op (no new transaction).
      await restarted.persistence.saveAll();
      expect(restarted.sync.writerState!.ownHead.lastSeq, seqAfterSave);
    });

    test('a deleted saved block stays deleted across a restart; the next save emits one independent DeleteBlocksChange', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final dev = device!;

      final page = await dev.pageSystem.loadPage(await welcomePageId(dev));
      final first = page.rootBlocks.single as TextBlockEntity;

      // Split into two SAVED blocks.
      dev.pageSystem.activePageId.value = page.id;
      page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: first.id, segmentIndex: 0, offset: 7));
      dev.pageSystem.editing.splitBlock(7);
      final secondId = page.rootBlocks[1].id;
      await dev.persistence.saveAll();
      expect(dev.persistence.saveStateOf(page.id).value.state, PageSaveState.clean);
      expect(page.rootBlocks, hasLength(2));

      // Delete the second saved block via the real editor action (backspace
      // at offset 0 merges it away).
      page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: secondId, segmentIndex: 0, offset: 0));
      dev.pageSystem.editing.deleteTextBack(0);
      expect(page.rootBlocks, hasLength(1));
      final liveText = (page.rootBlocks.single as TextBlockEntity).computeAllSegmentsText();

      // Persist the branch WAL, then hard-restart BEFORE the save.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(dev.sync.writerState!.loadBranches().records, hasLength(1));
      await dev.dispose();
      device = null;
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final restarted = device!;

      final reopened = await restarted.pageSystem.loadPage(await welcomePageId(restarted));
      expect(restarted.persistence.saveStateOf(reopened.id).value.state, PageSaveState.dirty);
      expect(reopened.rootBlocks, hasLength(1));
      expect(reopened.rootBlocks.single.id, first.id);
      expect((reopened.rootBlocks.single as TextBlockEntity).computeAllSegmentsText(), liveText);
      expect(reopened.blocks.containsKey(secondId), isFalse);

      // The next save retires exactly the deleted block.
      await restarted.persistence.saveAll();
      expect(restarted.persistence.saveStateOf(reopened.id).value.state, PageSaveState.clean);
      final tx = lastPublishedTx(restarted);
      final deleteChanges = tx.changes.whereType<DeleteBlocksChange>().toList();
      expect(deleteChanges, hasLength(1));
      expect(deleteChanges.single.blockId, secondId);
      expect(deleteChanges.single.toJson().keys, unorderedEquals(['kind', 'block', 'base', 'version']));
    });

    test('edits made while an async save is in flight stay dirty, durable, and out of the transaction', () async {
      final gate = _GatePublisher();
      device = await bind(Directory(p.join(tempDir.path, 'vault')), segmentPublisher: gate);
      final dev = device!;

      final page = await dev.pageSystem.loadPage(await welcomePageId(dev));
      final blockId = page.rootBlocks.single.id;
      await typeAtEnd(dev, page.id, blockId, ' AAA');

      final saveFuture = dev.persistence.savePage(page.id);
      unawaited(
        saveFuture.catchError((Object _) {
          // The failure also lands on the page's save-state notifier; this
          // guard only keeps the un-awaited future from tripping the zone.
        }),
      );
      gate.arm();
      await gate.entered.future; // the save is blocked inside the journal publish

      // Edit DURING the in-flight save.
      await typeAtEnd(dev, page.id, blockId, ' BBB');
      gate.release();

      await saveFuture;
      // The just-saved transaction covers the pre-flight snapshot only.
      final tx = lastPublishedTx(dev);
      final contentChange = tx.changes.whereType<FieldValueChange>().singleWhere((change) => change.field == 'content');
      expect(jsonEncode(contentChange.value), contains('AAA'));
      expect(jsonEncode(contentChange.value), isNot(contains('BBB')));

      // The during-save edit is still dirty and becomes durable.
      expect(dev.persistence.saveStateOf(page.id).value.state, PageSaveState.dirty);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final records = dev.sync.writerState!.loadBranches().records;
      expect(records, hasLength(1));
      expect(jsonEncode(records.single.current.map((state) => state.content).toList()), contains('BBB'));

      // A restart preserves it; the following save is a clean fast-forward
      // (no false conflict with our own just-saved state).
      await dev.dispose();
      device = null;
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final restarted = device!;
      final reopened = await restarted.pageSystem.loadPage(await welcomePageId(restarted));
      expect(restarted.persistence.saveStateOf(reopened.id).value.state, PageSaveState.dirty);
      expect(pageText(restarted, reopened.id), contains('AAA'));
      expect(pageText(restarted, reopened.id), contains('BBB'));

      await restarted.persistence.saveAll();
      expect(restarted.sync.fieldConflicts.value, isEmpty);
      expect(restarted.persistence.saveStateOf(reopened.id).value.state, PageSaveState.clean);
      expect(pageText(restarted, reopened.id), contains('AAA'));
      expect(pageText(restarted, reopened.id), contains('BBB'));
    });

    test('typed blocks and ref/blob/unknown inlines survive an unrelated text edit', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final dev = device!;

      const target = '11111111-2222-3333-4444-555555555555';
      final created = await _createTypedPage(dev);

      final page = await dev.pageSystem.loadPage(created.pageId);
      final typed = page.blocks[created.blockId]! as TextBlockEntity;
      expect(typed.wireType, 'task');

      // Unrelated edit: insert text at the very start of the block.
      dev.pageSystem.activePageId.value = page.id;
      page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: created.blockId, segmentIndex: 0, offset: 0));
      dev.pageSystem.editing.insertText(0, 'INSERTED ');
      await dev.persistence.saveAll();
      expect(dev.persistence.saveStateOf(page.id).value.state, PageSaveState.clean);

      // The saved content keeps every inline except the touched text;
      // block type and props are untouched.
      final tx = lastPublishedTx(dev);
      final contentChange = tx.changes.whereType<FieldValueChange>().singleWhere((change) => change.field == 'content');
      final value = (contentChange.value as List).cast<Map<String, Object?>>();
      expect(value[0]['type'], 'ref');
      expect(value[0]['target'], target);
      expect(value[0]['text'], 'INSERTED a link');
      expect(value[1], {'type': 'text', 'text': 'plain'});
      expect(value[2]['type'], 'x-unknown');
      expect(value[2]['foo'], 'bar');
      expect(value[2]['text'], 'mystery');
      expect(tx.changes.any((change) => change is FieldValueChange && change.field == 'type'), isFalse);

      final typedPage = dev.sync.readPage(created.pageId)!.blocks.single;
      expect(typedPage.type, 'task');
      expect(typedPage.props?['status'], 'doing');
      final segments = typedPage.segments!;
      expect(segments[1].type, 'text');
      expect(segments[1].fields['text'], 'plain');
      expect(segments[2].fields['foo'], 'bar');
    });

    test('closing a page while its save is in flight is NOT an editor delete', () async {
      final gate = _GatePublisher();
      device = await bind(Directory(p.join(tempDir.path, 'vault')), segmentPublisher: gate);
      final dev = device!;

      final page = await dev.pageSystem.loadPage(await welcomePageId(dev));
      final blockId = page.rootBlocks.single.id;
      await typeAtEnd(dev, page.id, blockId, ' SNAPSHOT');

      final saveFuture = dev.persistence.savePage(page.id);
      unawaited(
        saveFuture.catchError((Object _) {
          // Surfaced on the save-state notifier as well; guards the zone.
        }),
      );
      gate.arm();
      await gate.entered.future; // the save is blocked inside the journal publish

      // Close the page DURING the in-flight save.
      dev.pageSystem.closePage(page.id);
      gate.release();
      await saveFuture;

      // No fabricated deletion entered the journal, and the completed save
      // left no durable WAL behind.
      final tx = lastPublishedTx(dev);
      expect(tx.changes.whereType<DeleteBlocksChange>(), isEmpty);
      expect(dev.sync.writerState!.pendingPublications(), isEmpty);

      await dev.dispose();
      device = null;
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final restarted = device!;
      expect(restarted.sync.status.value, VaultRuntimeStatus.ready, reason: restarted.sync.recoveryError.value);
      expect(restarted.sync.writerState!.loadBranches().records, isEmpty);
      expect(restarted.sync.writerState!.pendingPublications(), isEmpty);

      // The page carries exactly the saved snapshot.
      final reopened = await restarted.pageSystem.loadPage(await welcomePageId(restarted));
      expect(pageText(restarted, reopened.id), contains('SNAPSHOT'));
      expect(restarted.persistence.saveStateOf(reopened.id).value.state, PageSaveState.clean);
    });

    test('a retired page root disappears from the readable catalog', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final dev = device!;

      final created = await dev.sync.createPage(title: 'doomed');
      expect(dev.sync.readPage(created.pageId), isNotNull);
      final paragraphId = MergeEngine().orderedChildren(dev.sync.mergeState, created.pageId).single;

      // Delete the page as one signed transaction: one independent delete
      // change per block, atomically bound by the transaction.
      final base = dev.sync.captureBase(created.pageId);
      final childBase = dev.sync.captureBase(paragraphId);
      final store = dev.sync.writerState!;
      final txId = TransactionId(dev.streamId, store.ownHead.lastSeq + 1);
      await dev.sync.publishSave(
        changes: [
          DeleteBlocksChange(blockId: created.pageId, base: base.baseFor('placement'), version: ValueVersionId(txId, 0)),
          DeleteBlocksChange(blockId: paragraphId, base: childBase.baseFor('placement'), version: ValueVersionId(txId, 1)),
        ],
        affectedBlockIds: [created.pageId, paragraphId],
        txId: txId,
      );

      expect(dev.sync.readPage(created.pageId), isNull);
      expect(dev.sync.mergeState.blocks[created.pageId]!.retired, isTrue);
      expect(dev.sync.mergeState.blocks[paragraphId]!.retired, isTrue);

      // Page deletion is N independent delete changes in one transaction:
      // exactly one per block, each carrying only block + base + version.
      final tx = lastPublishedTx(dev);
      final deleteChanges = tx.changes.whereType<DeleteBlocksChange>().toList();
      expect(deleteChanges, hasLength(2));
      expect(deleteChanges.map((change) => change.blockId), unorderedEquals([created.pageId, paragraphId]));
      for (final change in deleteChanges) {
        expect(change.toJson().keys, unorderedEquals(['kind', 'block', 'base', 'version']));
      }
    });

    test('a cross-page move updates both readable pages and keeps the block ID stable', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final dev = device!;

      final target = await dev.sync.createPage(title: 'target');
      final targetId = target.pageId;
      final sourceId = await welcomePageId(dev);
      final paragraphId = MergeEngine().orderedChildren(dev.sync.mergeState, sourceId).single;
      final childId = dev.ids.generateId();
      {
        final store = dev.sync.writerState!;
        final txId = TransactionId(dev.streamId, store.ownHead.lastSeq + 1);
        await dev.sync.publishSave(
          changes: [
            CreateBlockChange(
              blockId: childId,
              type: 'task',
              parentId: paragraphId,
              orderKey: 'n',
              content: const [
                {'type': 'text', 'text': 'child-of-paragraph'},
              ],
            ),
          ],
          affectedBlockIds: [childId],
          txId: txId,
        );
      }
      bool containsBlock(String pageId, String blockId) => dev.sync.readPage(pageId)!.blocks.any((block) => block.id == blockId);
      expect(containsBlock(sourceId, paragraphId), isTrue);
      expect(containsBlock(sourceId, childId), isTrue);
      expect(containsBlock(targetId, paragraphId), isFalse);

      final base = dev.sync.captureBase(paragraphId);
      final store = dev.sync.writerState!;
      final txId = TransactionId(dev.streamId, store.ownHead.lastSeq + 1);
      await dev.sync.publishSave(
        changes: [PlacementChange(blockId: paragraphId, parentId: targetId, orderKey: 'm', base: base.baseFor('placement'), version: ValueVersionId(txId, 0))],
        affectedBlockIds: [paragraphId],
        txId: txId,
      );

      expect(containsBlock(targetId, paragraphId), isTrue);
      expect(containsBlock(targetId, childId), isTrue);
      expect(containsBlock(sourceId, paragraphId), isFalse);
      expect(containsBlock(sourceId, childId), isFalse);
    });
    test('closing and reopening a dirty page restores the latest branch in the same process', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final dev = device!;

      final pageId = await welcomePageId(dev);
      final page = await dev.pageSystem.loadPage(pageId);
      await typeAtEnd(dev, page.id, page.rootBlocks.single.id, ' CLOSED-DIRTY');
      dev.pageSystem.closePage(page.id);

      expect(dev.sync.restoredBranches[page.id], isNotNull);
      final reopened = await dev.pageSystem.loadPage(pageId);
      expect(reopened.id, page.id);
      expect(dev.persistence.saveStateOf(page.id).value.state, PageSaveState.dirty);
      expect(pageText(dev, page.id), contains('CLOSED-DIRTY'));

      await dev.persistence.saveAll();
      expect(dev.sync.restoredBranches[page.id], isNull);
      dev.pageSystem.closePage(page.id);
      final clean = await dev.pageSystem.loadPage(pageId);
      expect(dev.persistence.saveStateOf(clean.id).value.state, PageSaveState.clean);
      expect(pageText(dev, clean.id), contains('CLOSED-DIRTY'));
    });

    test('renaming a page to its current title does not publish a transaction', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')));
      final dev = device!;

      final page = await dev.pageSystem.loadPage(await welcomePageId(dev));
      final head = dev.sync.writerState!.ownHead.lastSeq;
      final entries = dev.sync.writerState!.activeSegmentEntries().length;

      await dev.sync.renamePage(page.id, 'welcome');
      expect(dev.sync.writerState!.ownHead.lastSeq, head);
      expect(dev.sync.writerState!.activeSegmentEntries().length, entries);
      expect(dev.sync.writerState!.pendingPublications(), isEmpty);
    });

    test('storage bind opens an index that was not bound by the application adapter', () async {
      device = await bind(Directory(p.join(tempDir.path, 'vault')), openIndex: false);
      final dev = device!;

      expect(dev.sync.status.value, VaultRuntimeStatus.ready, reason: dev.sync.recoveryError.value);
      expect(dev.index.isBound, isTrue);
      final page = await dev.pageSystem.loadPage(await welcomePageId(dev));
      expect(page.rootBlocks, hasLength(1));
    });
  });
}

final class _GatePublisher implements SegmentPublisher {
  final Completer<void> entered = Completer<void>();
  final Completer<void> _release = Completer<void>();
  final IoSegmentPublisher _delegate = IoSegmentPublisher();

  /// Publishes pass through untouched until [arm] is called; the FIRST
  /// publish after arming blocks (the in-flight save under test).
  bool _armed = false;

  void arm() => _armed = true;

  void release() => _release.complete();

  @override
  Future<void> publishAtomic(String path, List<int> bytes) async {
    if (!_armed) {
      await _delegate.publishAtomic(path, bytes);
      return;
    }
    if (!entered.isCompleted) entered.complete();
    await _release.future;
    await _delegate.publishAtomic(path, bytes);
  }
}

Future<String> _pageText(RuntimeTestDevice dev) => welcomePageText(dev);

/// Creates a page whose block carries a non-paragraph type, props, and
/// ref/unknown inlines, through the real save pipeline.
Future<({String pageId, String blockId})> _createTypedPage(RuntimeTestDevice dev) async {
  final ids = dev.ids;
  final pageId = ids.generateId();
  final blockId = ids.generateId();
  await dev.sync.publishSave(
    changes: [
      CreateBlockChange(blockId: pageId, type: 'page', parentId: null, orderKey: 't', props: const {'title': 'typed'}),
      CreateBlockChange(
        blockId: blockId,
        type: 'task',
        parentId: pageId,
        orderKey: 'n',
        props: const {'status': 'doing'},
        content: const [
          {'type': 'ref', 'target': '11111111-2222-3333-4444-555555555555', 'text': 'a link'},
          {'type': 'text', 'text': 'plain'},
          {'type': 'x-unknown', 'foo': 'bar', 'text': 'mystery'},
        ],
      ),
    ],
    affectedBlockIds: [pageId, blockId],
  );
  return (pageId: pageId, blockId: blockId);
}
