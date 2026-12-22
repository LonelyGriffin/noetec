// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/page_edit_action.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_record.dart';
import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/vault_runtime_harness.dart';

void main() {
  late Directory tempDir;
  late String ownerKey;
  late String ownerPublicKey;

  const userId = '11111111-2222-3333-4444-555555555555';
  const deviceId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';

  RuntimeTestDevice? device;

  Future<RuntimeTestDevice> bind(Directory root, {SegmentPublisher? segmentPublisher}) {
    return RuntimeTestDevice.bind(
      root,
      isVaultCreation: true,
      user: UserIdentity(userId: userId, name: 'Owner', publicKey: ownerPublicKey),
      privateKey: ownerKey,
      device: DeviceIdentity(uuid: deviceId, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: ownerPublicKey,
      segmentPublisher: segmentPublisher,
    );
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-persistence-test-');
    final keys = await CryptoServiceImpl().deriveIdentityKeyPair(List.filled(32, 7));
    ownerKey = keys.privateKeyBase64Url;
    ownerPublicKey = keys.publicKeyBase64Url;
  });

  tearDown(() async {
    await device?.dispose();
    device = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<String> createStructuredPage(RuntimeTestDevice dev, {required String pageId, required List<CreateBlockChange> blocks}) async {
    await dev.sync.publishSave(
      changes: [
        CreateBlockChange(blockId: pageId, type: 'page', parentId: null, orderKey: 't', props: const {'title': 'test'}),
        ...blocks,
      ],
      affectedBlockIds: [pageId, for (final block in blocks) block.blockId],
    );
    return pageId;
  }

  Future<void> flushWal() async {
    await Future<void>.delayed(const Duration(milliseconds: 450));
  }

  group('PersistenceSystem branch WAL —', () {
    test('deleting all blocks persists an empty WAL over a previous record and stays empty after restart', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-delete-all';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(
            blockId: 'b1',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'n',
            content: [
              {'type': 'text', 'text': 'first'},
            ],
          ),
          CreateBlockChange(
            blockId: 'b2',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 't',
            content: [
              {'type': 'text', 'text': 'second'},
            ],
          ),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
      dev.pageSystem.editing.insertText(5, '!');
      await flushWal();
      expect(dev.sync.writerState!.loadBranches().records.single.current, hasLength(2));

      for (final block in page.rootBlocks.toList()) {
        page.removeBlock(block.id);
      }
      dev.pageSystem.actionDispatcher.dispatch(pageId, const ReplaceTextAction(blockId: 'b1', flatStart: 0, flatEnd: 0, replacement: ''));
      await flushWal();

      final savedRecords = dev.sync.writerState!.loadBranches().records;
      expect(savedRecords, hasLength(1));
      expect(savedRecords.single.current, isEmpty, reason: 'deleting all blocks must overwrite the previous WAL');

      await dev.dispose();
      device = null;
      device = await bind(root);
      final restarted = device!;

      final reopened = await restarted.pageSystem.loadPage(pageId);
      expect(reopened.rootBlocks, isEmpty);
      expect(restarted.persistence.saveStateOf(pageId).value.state, PageSaveState.dirty);

      await restarted.persistence.savePage(pageId);
      expect(restarted.persistence.saveStateOf(pageId).value.state, PageSaveState.clean);
      final txEntries = restarted.sync.writerState!.activeSegmentEntries();
      final lastTx = const SyncTransactionCodec().decode(txEntries.last.txBytes);
      expect(lastTx.changes.whereType<DeleteBlocksChange>().map((c) => c.blockId).toSet(), {'b1', 'b2'});
    });

    test('recovery restores props, wireType, nested parent-first order, sibling order, and unknown inline data', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-structured';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(
            blockId: 'b-root',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'a',
            content: [
              {'type': 'text', 'text': 'root'},
            ],
          ),
          CreateBlockChange(
            blockId: 'z-parent',
            type: 'task',
            parentId: pageId,
            orderKey: 'n',
            props: {'status': 'todo'},
            content: [
              {'type': 'text', 'text': 'parent'},
            ],
          ),
          CreateBlockChange(
            blockId: 'm-child',
            type: 'paragraph',
            parentId: 'z-parent',
            orderKey: 'n',
            content: [
              {'type': 'text', 'text': 'child'},
            ],
          ),
        ],
      );

      final baseIds = ['b-root', 'z-parent', 'm-child'];
      final base = [for (final id in baseIds) dev.sync.captureBase(id)];
      final record = BranchWalRecord(
        branchId: pageId,
        base: base,
        current: [
          BlockSaveState(
            blockId: 'b-root',
            type: 'paragraph',
            content: const [
              {'type': 'text', 'text': 'root edited'},
            ],
            parentId: pageId,
            orderKey: 'a',
          ),
          BlockSaveState(
            blockId: 'c-created',
            type: 'custom-opaque',
            props: const {'tag': 'new'},
            content: const [
              {'type': 'text', 'text': 'created'},
            ],
            parentId: pageId,
            orderKey: 'c',
          ),
          // Lexicographically before its parent 'z-parent': BranchWalRecord
          // sorts current by blockId, so replay must not rely on list order.
          BlockSaveState(
            blockId: 'm-child',
            type: 'paragraph',
            content: const [
              {
                'type': 'x-opaque',
                'text': 'keep',
                'payload': {'k': 1},
              },
            ],
            parentId: 'z-parent',
            orderKey: 'n',
          ),
          BlockSaveState(
            blockId: 'z-parent',
            type: 'task',
            props: const {'status': 'done', 'extra': 42},
            content: const [
              {'type': 'text', 'text': 'parent edited'},
            ],
            parentId: pageId,
            orderKey: 'b',
          ),
        ],
        createdBlockIds: const {'c-created'},
      );
      dev.sync.writerState!.saveBranch(record);

      await dev.dispose();
      device = null;
      device = await bind(root);
      final restarted = device!;

      final page = await restarted.pageSystem.loadPage(pageId);
      expect(page.rootBlocks.map((b) => b.id).toList(), ['b-root', 'z-parent', 'c-created']);

      final parent = page.getBlockById('z-parent') as TextBlockEntity;
      expect(parent.parentId, isNull);
      expect(parent.wireType, 'task');
      expect(parent.props, {'status': 'done', 'extra': 42});
      expect(parent.computeAllSegmentsText(), 'parent edited');
      expect(parent.children.map((b) => b.id).toList(), ['m-child']);

      final child = page.getBlockById('m-child') as TextBlockEntity;
      expect(child.parentId, 'z-parent');
      expect(page.rootBlocks.any((b) => b.id == 'm-child'), isFalse);
      expect(child.segments.single.extraFields, {
        'type': 'x-opaque',
        'payload': {'k': 1},
      });

      final created = page.getBlockById('c-created') as TextBlockEntity;
      expect(created.wireType, 'custom-opaque');
      expect(created.props, {'tag': 'new'});
    });
  });

  test('an action dispatched for a background page updates that page WAL, not activePageId', () async {
    final root = Directory(p.join(tempDir.path, 'vault'));
    device = await bind(root);
    final dev = device!;
    for (final pageId in ['page-fg', 'page-bg']) {
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [CreateBlockChange(blockId: '$pageId-b1', type: 'paragraph', parentId: pageId, orderKey: 'n')],
      );
    }
    await dev.pageSystem.loadPage('page-fg');
    await dev.pageSystem.loadPage('page-bg');
    dev.pageSystem.activePageId.value = 'page-fg';
    dev.pageSystem.openPages['page-bg']!.selection.value = const SingleCursorSelectionEntity(
      cursorPos: CursorPositionInTextBlock(blockId: 'page-bg-b1', segmentIndex: 0, offset: 0),
    );

    dev.pageSystem.editing.insertText(0, 'bg-edit', pageId: 'page-bg');
    await flushWal();

    final records = dev.sync.writerState!.loadBranches().records;
    expect(records.map((r) => r.branchId), ['page-bg']);
    expect(dev.persistence.saveStateOf('page-fg').value.state, PageSaveState.clean);
  });

  group('PersistenceSystem snapshot order keys —', () {
    test('plain text edit preserves base order keys and produces no PlacementChange via SaveTransactionBuilder', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-order';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(
            blockId: 'b1',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'c',
            content: [
              {'type': 'text', 'text': 'one'},
            ],
          ),
          CreateBlockChange(
            blockId: 'b2',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'j',
            content: [
              {'type': 'text', 'text': 'two'},
            ],
          ),
          CreateBlockChange(
            blockId: 'b3',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'r',
            content: [
              {'type': 'text', 'text': 'three'},
            ],
          ),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b2', segmentIndex: 0, offset: 3));
      dev.pageSystem.editing.insertText(3, '!');
      await flushWal();

      final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
      final keysById = {for (final state in wal.current) state.blockId: state.orderKey};
      expect(keysById, {'b1': 'c', 'b2': 'j', 'b3': 'r'});

      final changes = SaveTransactionBuilder(schemas: dev.sync.mergeState.schemas).buildChanges(
        txId: TransactionId(StreamId('aaaaaaaa-5555-4000-8000-000000000001', '00000000-6666-4000-8000-00000000000a'), 99),
        base: wal.base,
        current: wal.current,
        createdBlockIds: wal.createdBlockIds,
        deletes: wal.deletes,
      );
      expect(changes.whereType<PlacementChange>(), isEmpty);
      expect(changes.whereType<FieldValueChange>().map((c) => (c.blockId, c.field)).toList(), [('b2', 'content')]);

      await dev.persistence.savePage(pageId);
      final savedTx = const SyncTransactionCodec().decode(dev.sync.writerState!.activeSegmentEntries().last.txBytes);
      expect(savedTx.changes.whereType<PlacementChange>(), isEmpty);
      expect(savedTx.changes, hasLength(1));
    });

    test('inserted block receives a valid fractional key between neighbors while existing keys stay stable', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-insert';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(
            blockId: 'b1',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'c',
            content: [
              {'type': 'text', 'text': 'one'},
            ],
          ),
          CreateBlockChange(
            blockId: 'b2',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'j',
            content: [
              {'type': 'text', 'text': 'two'},
            ],
          ),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 3));
      dev.pageSystem.editing.splitBlock(3);
      await flushWal();

      final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
      expect(wal.current.map((s) => s.blockId), contains('b1'));
      final keys = {for (final state in wal.current) state.blockId: state.orderKey};
      final newKey = keys[page.rootBlocks[1].id]!;
      expect(FractionalOrderKeys.compare('c', newKey), lessThan(0));
      expect(FractionalOrderKeys.compare(newKey, 'j'), lessThan(0));
      expect(keys['b1'], 'c');
      expect(keys['b2'], 'j');
      expect(wal.createdBlockIds, {page.rootBlocks[1].id});

      await dev.persistence.savePage(pageId);
      final savedTx = const SyncTransactionCodec().decode(dev.sync.writerState!.activeSegmentEntries().last.txBytes);
      expect(savedTx.changes.whereType<PlacementChange>(), isEmpty);
      expect(savedTx.changes.whereType<CreateBlockChange>(), hasLength(1));
    });

    test('moved block gets a new key without re-keying untouched siblings', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-move';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(blockId: 'b1', type: 'paragraph', parentId: pageId, orderKey: 'd'),
          CreateBlockChange(blockId: 'b2', type: 'paragraph', parentId: pageId, orderKey: 'n'),
          CreateBlockChange(blockId: 'b3', type: 'paragraph', parentId: pageId, orderKey: 't'),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      final b3 = page.getBlockById('b3')!;
      page.addBlockAt(b3, 0);
      dev.pageSystem.actionDispatcher.dispatch(pageId, const ReplaceTextAction(blockId: 'b1', flatStart: 0, flatEnd: 0, replacement: ''));
      await flushWal();

      final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
      final keys = {for (final state in wal.current) state.blockId: state.orderKey};
      expect(keys['b1'], 'd');
      expect(keys['b2'], 'n');
      expect(FractionalOrderKeys.compare(keys['b3']!, 'd'), lessThan(0));
      expect(page.rootBlocks.map((b) => b.id).toList(), ['b3', 'b1', 'b2']);
    });

    test('moving b1 after b2 emits only one PlacementChange on b1', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-move-end';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(blockId: 'b1', type: 'paragraph', parentId: pageId, orderKey: 'n'),
          CreateBlockChange(blockId: 'b2', type: 'paragraph', parentId: pageId, orderKey: 't'),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      final b1 = page.getBlockById('b1')!;
      page.addBlockAt(b1, 1);
      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 0));
      dev.pageSystem.editing.insertText(0, 'x');
      await flushWal();

      final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
      final keys = {for (final state in wal.current) state.blockId: state.orderKey};
      final keptBaseKey = (keys['b2'] == 't' && FractionalOrderKeys.compare('t', keys['b1']!) < 0) || (keys['b1'] == 'n' && FractionalOrderKeys.compare(keys['b2']!, 'n') < 0);
      expect(keptBaseKey, isTrue, reason: 'one sibling keeps its base key and the other sorts after b2');
      expect(page.rootBlocks.map((b) => b.id).toList(), ['b2', 'b1']);

      await dev.persistence.savePage(pageId);
      final savedTx = const SyncTransactionCodec().decode(dev.sync.writerState!.activeSegmentEntries().last.txBytes);
      expect(savedTx.changes.whereType<PlacementChange>(), hasLength(1));
      expect((dev.sync.readPage(pageId)!.blocks.map((b) => b.id).toList()), ['b2', 'b1']);
    });

    test('equal base order keys survive a text edit without PlacementChange', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-equal-keys';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(
            blockId: 'b1',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'n',
            content: [
              {'type': 'text', 'text': 'one'},
            ],
          ),
          CreateBlockChange(
            blockId: 'b2',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'n',
            content: [
              {'type': 'text', 'text': 'two'},
            ],
          ),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b2', segmentIndex: 0, offset: 3));
      dev.pageSystem.editing.insertText(3, '!');
      await flushWal();

      final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
      final changes = SaveTransactionBuilder(schemas: dev.sync.mergeState.schemas).buildChanges(txId: TransactionId(dev.streamId, 99), base: wal.base, current: wal.current);
      expect(changes.whereType<PlacementChange>(), isEmpty);
      expect(changes, hasLength(1));
    });

    test('insert before the a-floor and between a and aa rebalance deterministically and keep order after save/reopen', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-floor';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(blockId: 'b1', type: 'paragraph', parentId: pageId, orderKey: 'a'),
          CreateBlockChange(blockId: 'b2', type: 'paragraph', parentId: pageId, orderKey: 'aa'),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      final insertedFirst = TextBlockEntity(id: 'b0');
      page.addBlockAt(insertedFirst, 0);
      final insertedMiddle = TextBlockEntity(id: 'b-mid');
      page.addBlockAt(insertedMiddle, 2);
      dev.pageSystem.actionDispatcher.dispatch(pageId, const ReplaceTextAction(blockId: 'b1', flatStart: 0, flatEnd: 0, replacement: ''));
      await flushWal();

      final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
      final keysById = {for (final s in wal.current) s.blockId: s.orderKey};
      final orderedIds = page.rootBlocks.map((b) => b.id).toList();
      for (var i = 0; i < orderedIds.length; i++) {
        FractionalOrderKeys.validate(keysById[orderedIds[i]]!);
        if (i > 0) {
          expect(FractionalOrderKeys.compare(keysById[orderedIds[i - 1]]!, keysById[orderedIds[i]]!), lessThan(0));
        }
      }

      await dev.persistence.savePage(pageId);
      expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.clean);
      await dev.dispose();
      device = null;
      device = await bind(root);
      final reopened = await device!.pageSystem.loadPage(pageId);
      expect(reopened.rootBlocks.map((b) => b.id).toList(), ['b0', 'b1', 'b-mid', 'b2']);
    });
    for (final count in [17, 26, 35]) {
      test('rebalance of $count siblings produces unique strictly increasing keys across save/reopen', () async {
        final root = Directory(p.join(tempDir.path, 'vault'));
        device = await bind(root);
        final dev = device!;
        final pageId = 'page-rebalance-$count';
        final originalIds = [for (var i = 0; i < count - 1; i++) 'block-${i.toString().padLeft(3, '0')}'];
        await createStructuredPage(
          dev,
          pageId: pageId,
          blocks: [
            for (var i = 0; i < originalIds.length; i++) CreateBlockChange(blockId: originalIds[i], type: 'paragraph', parentId: pageId, orderKey: i == 0 ? 'a' : _keyAt(i)),
          ],
        );

        final page = await dev.pageSystem.loadPage(pageId);
        expect(page.rootBlocks.map((b) => b.id).toList(), originalIds);

        page.addBlockAt(TextBlockEntity(id: 'inserted-first'), 0);
        dev.pageSystem.actionDispatcher.dispatch(pageId, const ReplaceTextAction(blockId: 'block-000', flatStart: 0, flatEnd: 0, replacement: ''));
        await flushWal();

        final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
        final keysById = {for (final s in wal.current) s.blockId: s.orderKey};
        final expectedOrder = ['inserted-first', ...originalIds];
        expect(page.rootBlocks.map((b) => b.id).toList(), expectedOrder);

        final orderedKeys = [for (final id in expectedOrder) keysById[id]!];
        expect(orderedKeys.toSet(), hasLength(count), reason: 'all $count sibling keys must be unique');
        for (var i = 0; i < orderedKeys.length; i++) {
          FractionalOrderKeys.validate(orderedKeys[i]);
          if (i > 0) {
            expect(FractionalOrderKeys.compare(orderedKeys[i - 1], orderedKeys[i]), lessThan(0));
          }
        }

        await dev.persistence.savePage(pageId);
        expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.clean);
        await dev.dispose();
        device = null;
        device = await bind(root);
        final reopened = await device!.pageSystem.loadPage(pageId);
        expect(reopened.rootBlocks.map((b) => b.id).toList(), expectedOrder);
      });
    }

    test('explicit swap of equal-key siblings [b1(n), b2(n)] -> [b2, b1] pins the new order across save/reopen', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-equal-swap';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(blockId: 'b1', type: 'paragraph', parentId: pageId, orderKey: 'n'),
          CreateBlockChange(blockId: 'b2', type: 'paragraph', parentId: pageId, orderKey: 'n'),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      expect(page.rootBlocks.map((b) => b.id).toList(), ['b1', 'b2']);

      final b2 = page.getBlockById('b2')!;
      page.addBlockAt(b2, 0);
      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b2', segmentIndex: 0, offset: 0));
      dev.pageSystem.editing.insertText(0, 'x');
      await flushWal();

      await dev.persistence.savePage(pageId);
      final savedTx = const SyncTransactionCodec().decode(dev.sync.writerState!.activeSegmentEntries().last.txBytes);
      expect(savedTx.changes.whereType<PlacementChange>(), hasLength(1));

      await dev.dispose();
      device = null;
      device = await bind(root);
      final reopened = await device!.pageSystem.loadPage(pageId);
      expect(reopened.rootBlocks.map((b) => b.id).toList(), ['b2', 'b1']);
    });
  });

  test('closing and reopening a page during an in-flight save does not clobber the new branch, WAL, or save-state', () async {
    final root = Directory(p.join(tempDir.path, 'vault'));
    final gate = _GateSegmentPublisher();
    device = await bind(root, segmentPublisher: gate);
    final dev = device!;
    const pageId = 'page-reopen-save';
    await createStructuredPage(
      dev,
      pageId: pageId,
      blocks: [
        CreateBlockChange(
          blockId: 'b1',
          type: 'paragraph',
          parentId: pageId,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': 'hello'},
          ],
        ),
      ],
    );

    final oldPage = await dev.pageSystem.loadPage(pageId);
    oldPage.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
    dev.pageSystem.editing.insertText(5, ' first');

    gate.arm();
    final saveFuture = dev.persistence.savePage(pageId);
    unawaited(saveFuture.catchError((Object _) {}));
    await gate.entered.future;

    dev.pageSystem.closePage(pageId);
    final reopened = await dev.pageSystem.loadPage(pageId);
    expect(identical(reopened, oldPage), isFalse);
    final newNotifier = dev.persistence.saveStateOf(pageId);
    expect(newNotifier.value.state, PageSaveState.dirty);

    reopened.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11));
    dev.pageSystem.editing.insertText(11, ' second');
    reopened.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 6));
    dev.pageSystem.editing.splitBlock(6);
    await flushWal();

    gate.release();
    await saveFuture;

    expect(identical(dev.pageSystem.openPages[pageId], reopened), isTrue);
    expect(identical(dev.persistence.saveStateOf(pageId), newNotifier), isTrue);
    expect(newNotifier.value.state, PageSaveState.dirty, reason: 'the old save must not mark the reopened session clean');

    final records = dev.sync.writerState!.loadBranches().records;
    expect(records, hasLength(1), reason: 'the old save must not delete the reopened session WAL');
    expect(records.single.current, hasLength(2));

    final savedBeforeReopenSave = dev.sync.readPage(pageId)!;
    expect(savedBeforeReopenSave.blocks.single.segments!.single.fields['text'], 'hello first');
  });

  test('closing again after a reopen during an in-flight save keeps the second session WAL intact', () async {
    final root = Directory(p.join(tempDir.path, 'vault'));
    final gate = _GateSegmentPublisher();
    device = await bind(root, segmentPublisher: gate);
    final dev = device!;
    const pageId = 'page-reopen-twice';
    await createStructuredPage(
      dev,
      pageId: pageId,
      blocks: [
        CreateBlockChange(
          blockId: 'b1',
          type: 'paragraph',
          parentId: pageId,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': 'hello'},
          ],
        ),
      ],
    );

    final oldPage = await dev.pageSystem.loadPage(pageId);
    oldPage.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
    dev.pageSystem.editing.insertText(5, ' first');

    gate.arm();
    final saveFuture = dev.persistence.savePage(pageId);
    unawaited(saveFuture.catchError((Object _) {}));
    await gate.entered.future;

    dev.pageSystem.closePage(pageId);
    final reopened = await dev.pageSystem.loadPage(pageId);
    reopened.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11));
    dev.pageSystem.editing.insertText(11, ' second');
    dev.pageSystem.closePage(pageId);

    gate.release();
    await saveFuture;

    final reopenedAfterSave = await dev.pageSystem.loadPage(pageId);
    expect((reopenedAfterSave.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText(), 'hello first second');
    expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.dirty);

    await dev.persistence.savePage(pageId);
    final publishedTexts = [
      for (final entry in dev.sync.writerState!.activeSegmentEntries())
        for (final change in const SyncTransactionCodec().decode(entry.txBytes).changes)
          if (change is FieldValueChange && change.field == 'content') (change.value as List).map((inline) => (inline as Map)['text']).join(),
    ];
    expect(publishedTexts, ['hello first', 'hello first second']);
  });

  test('editing during an in-flight save and closing without reopen keeps the newer durable WAL', () async {
    final root = Directory(p.join(tempDir.path, 'vault'));
    final gate = _GateSegmentPublisher();
    device = await bind(root, segmentPublisher: gate);
    final dev = device!;
    const pageId = 'page-edit-then-close';
    await createStructuredPage(
      dev,
      pageId: pageId,
      blocks: [
        CreateBlockChange(
          blockId: 'b1',
          type: 'paragraph',
          parentId: pageId,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': 'hello'},
          ],
        ),
      ],
    );

    final page = await dev.pageSystem.loadPage(pageId);
    page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
    dev.pageSystem.editing.insertText(5, ' first');

    gate.arm();
    final saveFuture = dev.persistence.savePage(pageId);
    unawaited(saveFuture.catchError((Object _) {}));
    await gate.entered.future;

    page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11));
    dev.pageSystem.editing.insertText(11, ' second');
    dev.pageSystem.closePage(pageId);

    gate.release();
    await saveFuture;

    expect(dev.sync.writerState!.loadBranches().records, hasLength(1));
    final reopened = await dev.pageSystem.loadPage(pageId);
    expect((reopened.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText(), 'hello first second');
    expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.dirty);
  });

  test('simple close without reopen after an in-flight save cleans up the covered WAL', () async {
    final root = Directory(p.join(tempDir.path, 'vault'));
    final gate = _GateSegmentPublisher();
    device = await bind(root, segmentPublisher: gate);
    final dev = device!;
    const pageId = 'page-simple-close';
    await createStructuredPage(
      dev,
      pageId: pageId,
      blocks: [
        CreateBlockChange(
          blockId: 'b1',
          type: 'paragraph',
          parentId: pageId,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': 'hello'},
          ],
        ),
      ],
    );

    final page = await dev.pageSystem.loadPage(pageId);
    page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
    dev.pageSystem.editing.insertText(5, ' first');

    gate.arm();
    final saveFuture = dev.persistence.savePage(pageId);
    unawaited(saveFuture.catchError((Object _) {}));
    await gate.entered.future;

    dev.pageSystem.closePage(pageId);
    gate.release();
    await saveFuture;

    expect(dev.sync.writerState!.loadBranches().records, isEmpty);
    final reopened = await dev.pageSystem.loadPage(pageId);
    expect((reopened.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText(), 'hello first');
    expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.clean);
  });

  test('no-change save drops the branch without publishing a new transaction', () async {
    final root = Directory(p.join(tempDir.path, 'vault'));
    device = await bind(root);
    final dev = device!;
    const pageId = 'page-no-change';
    await createStructuredPage(
      dev,
      pageId: pageId,
      blocks: [
        CreateBlockChange(
          blockId: 'b1',
          type: 'paragraph',
          parentId: pageId,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': 'hello'},
          ],
        ),
      ],
    );

    final page = await dev.pageSystem.loadPage(pageId);
    final initialTxCount = dev.sync.writerState!.activeSegmentEntries().length;
    page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
    dev.pageSystem.editing.insertText(5, 'x');
    dev.pageSystem.editing.deleteTextBack(6);

    await dev.persistence.savePage(pageId);

    expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.clean);
    expect(dev.sync.writerState!.loadBranches().records, isEmpty);
    expect(dev.sync.writerState!.activeSegmentEntries(), hasLength(initialTxCount));
  });

  test('failed save after the gate does not clobber a reopened notifier or a closed session WAL', () async {
    final root = Directory(p.join(tempDir.path, 'vault'));
    final gate = _GateSegmentPublisher();
    device = await bind(root, segmentPublisher: gate);
    final dev = device!;
    const pageId = 'page-failed-save';
    await createStructuredPage(
      dev,
      pageId: pageId,
      blocks: [
        CreateBlockChange(
          blockId: 'b1',
          type: 'paragraph',
          parentId: pageId,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': 'hello'},
          ],
        ),
      ],
    );

    final page = await dev.pageSystem.loadPage(pageId);
    page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
    dev.pageSystem.editing.insertText(5, ' first');

    gate.arm(failWith: StateError('publish failed'));
    final saveFuture = dev.persistence.savePage(pageId);
    unawaited(saveFuture.catchError((Object _) {}));
    await gate.entered.future;

    dev.pageSystem.closePage(pageId);
    await dev.pageSystem.loadPage(pageId);
    final newNotifier = dev.persistence.saveStateOf(pageId);

    gate.release();
    await expectLater(saveFuture, throwsStateError);

    expect(identical(dev.persistence.saveStateOf(pageId), newNotifier), isTrue);
    expect(newNotifier.value.state, PageSaveState.dirty, reason: 'the failed old save must not overwrite the reopened notifier');
    expect(dev.sync.writerState!.loadBranches().records, hasLength(1));

    final reopened = dev.pageSystem.openPages[pageId]!;
    reopened.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11));
    dev.pageSystem.editing.insertText(11, ' more');

    gate.arm(failWith: StateError('publish failed again'));
    final secondSave = dev.persistence.savePage(pageId);
    unawaited(secondSave.catchError((Object _) {}));
    await gate.entered.future;
    dev.pageSystem.closePage(pageId);
    gate.release();
    await expectLater(secondSave, throwsStateError);

    expect(dev.sync.writerState!.loadBranches().records, hasLength(1));
    final reopenedAgain = await dev.pageSystem.loadPage(pageId);
    expect((reopenedAgain.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText(), 'hello first more');
    expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.dirty);
  });

  group('PersistenceSystem content presence and custom blocks —', () {
    test('content:null block survives sibling edit, save, and reopen without becoming text empty string', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-null-content';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(blockId: 'b-null', type: 'custom-empty', parentId: pageId, orderKey: 'a', content: null, props: const {'keep': 1}),
          CreateBlockChange(
            blockId: 'b-text',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'n',
            content: [
              {'type': 'text', 'text': 'hi'},
            ],
          ),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      final nullBlock = page.getBlockById('b-null') as TextBlockEntity;
      expect(nullBlock.hasContent, isFalse);

      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b-text', segmentIndex: 0, offset: 2));
      dev.pageSystem.editing.insertText(2, '!');
      await dev.persistence.savePage(pageId);

      final saved = dev.sync.readPage(pageId)!;
      expect(saved.blocks.singleWhere((b) => b.id == 'b-null').segments, isNull);
      expect(saved.blocks.singleWhere((b) => b.id == 'b-null').props, {'keep': 1});
      expect(saved.blocks.singleWhere((b) => b.id == 'b-text').segments!.single.fields['text'], 'hi!');

      // A crash before saving restores hasContent=false from the branch WAL.
      final restartedDev = dev;
      restartedDev.pageSystem.openPages[pageId]!.selection.value = const SingleCursorSelectionEntity(
        cursorPos: CursorPositionInTextBlock(blockId: 'b-text', segmentIndex: 0, offset: 3),
      );
      restartedDev.pageSystem.editing.insertText(3, '?');
      await flushWal();
      await restartedDev.dispose();
      device = null;
      device = await bind(root);
      final reopened = await device!.pageSystem.loadPage(pageId);
      expect((reopened.getBlockById('b-null') as TextBlockEntity).hasContent, isFalse);
      await device!.persistence.savePage(pageId);
      expect(device!.sync.readPage(pageId)!.blocks.singleWhere((b) => b.id == 'b-null').segments, isNull);
    });

    test('single-line and multi-line clipboard paste into a content:null block mark content present and save the pasted text', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-null-paste';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(blockId: 'b-single', type: 'paragraph', parentId: pageId, orderKey: 'a', content: null),
          CreateBlockChange(blockId: 'b-multi', type: 'paragraph', parentId: pageId, orderKey: 'n', content: null),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      final single = page.getBlockById('b-single') as TextBlockEntity;
      final multi = page.getBlockById('b-multi') as TextBlockEntity;
      single.hasContent = false;
      multi.hasContent = false;

      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b-single', segmentIndex: 0, offset: 0));
      dev.pageSystem.clipboard.paste('pasted single', pageId: pageId);
      expect(single.hasContent, isTrue);

      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b-multi', segmentIndex: 0, offset: 0));
      dev.pageSystem.clipboard.paste('one\n\ntwo\n\nthree', pageId: pageId);
      expect(multi.hasContent, isTrue);

      await dev.persistence.savePage(pageId);
      expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.clean);
      final saved = dev.sync.readPage(pageId)!;
      expect(saved.blocks.map((b) => b.segments!.single.fields['text']).toList(), ['pasted single', 'one', 'two', 'three']);
    });

    test('custom non-text BlockEntity keeps its base state on save and is never deleted; new unsupported block fails safely', () async {
      final root = Directory(p.join(tempDir.path, 'vault'));
      device = await bind(root);
      final dev = device!;
      const pageId = 'page-custom-block';
      await createStructuredPage(
        dev,
        pageId: pageId,
        blocks: [
          CreateBlockChange(
            blockId: 'b-text',
            type: 'paragraph',
            parentId: pageId,
            orderKey: 'a',
            content: [
              {'type': 'text', 'text': 'edit'},
            ],
          ),
          CreateBlockChange(
            blockId: 'b-custom',
            type: 'x-custom',
            parentId: pageId,
            orderKey: 'n',
            props: const {'k': 'v'},
            content: [
              {'type': 'x-opaque', 'payload': 42},
            ],
          ),
        ],
      );

      final page = await dev.pageSystem.loadPage(pageId);
      final custom = _CustomBlockEntity(id: 'b-custom', parentId: null);
      final oldCustom = page.getBlockById('b-custom')!;
      final index = page.rootBlocks.indexOf(oldCustom);
      oldCustom.children.add(TextBlockEntity(id: 'b-custom-child', parentId: 'b-custom'));
      page.addBlockAt(custom, index);
      page.blocks['b-custom-child'] = oldCustom.children.single;

      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b-text', segmentIndex: 0, offset: 4));
      dev.pageSystem.editing.insertText(4, '!');
      await flushWal();

      final wal = dev.sync.writerState!.loadBranches().records.single.toEditorBranch();
      final customState = wal.current.singleWhere((s) => s.blockId == 'b-custom');
      expect(customState.type, 'x-custom');
      expect(customState.props, {'k': 'v'});

      await dev.persistence.savePage(pageId);
      expect(dev.persistence.saveStateOf(pageId).value.state, PageSaveState.clean);
      final saved = dev.sync.readPage(pageId)!;
      final savedCustom = saved.blocks.singleWhere((b) => b.id == 'b-custom');
      expect(savedCustom.type, 'x-custom');
      expect(savedCustom.props, {'k': 'v'});
      expect(savedCustom.segments!.single.type, 'x-opaque');

      page.addBlock(_CustomBlockEntity(id: 'new-unsupported'), 'b-text');
      expect(() => dev.pageSystem.editing.insertText(0, 'y'), returnsNormally);
      await flushWal();
      expect(dev.sync.writerState!.loadBranches().records.singleOrNull, isNull);
    });
  });
}

final class _CustomBlockEntity extends BlockEntity {
  _CustomBlockEntity({required super.id, super.parentId});
}

String _keyAt(int index) {
  if (index < 26) return 'm${String.fromCharCode(0x61 + index)}';
  return 'n${String.fromCharCode(0x61 + index - 26)}';
}

final class _GateSegmentPublisher implements SegmentPublisher {
  Completer<void> entered = Completer<void>();
  Completer<void> _release = Completer<void>();
  final IoSegmentPublisher _delegate = IoSegmentPublisher();
  StateError? _failure;
  bool _armed = false;

  void arm({StateError? failWith}) {
    entered = Completer<void>();
    _release = Completer<void>();
    _failure = failWith;
    _armed = true;
  }

  void release() => _release.complete();

  @override
  Future<void> publishAtomic(String path, List<int> bytes) async {
    if (_armed) {
      if (!entered.isCompleted) entered.complete();
      await _release.future;
      final failure = _failure;
      if (failure != null) throw failure;
    }
    await _delegate.publishAtomic(path, bytes);
  }
}
