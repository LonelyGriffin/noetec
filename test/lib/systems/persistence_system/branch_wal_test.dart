// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Deterministic WAL round-trip of unsaved editing branches through the v3
// writer state (STORAGE_REDESIGN_PLAN.md §11, §14 "replay(WAL) == live
// model"): the original save-base versions (BlockSaveBase.fieldBaseVersions),
// BlockSaveState values with deletedProps, staged per-block deletes, and
// every created block ID must survive a save → restart → load cycle, and
// a restored branch must build the same save transaction as the original.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/service/json_values.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_codec.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_record.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory tempDir;
  late String statePath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec_branch_wal_test');
    statePath = WriterStateStore.stateFilePathFor(p.join(tempDir.path, 'vault'));
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  final stream = StreamId('aaaaaaaa-5555-4000-8000-000000000001', '00000000-6666-4000-8000-00000000000a');
  final txId = TransactionId(stream, 7);

  BlockSaveBase baseOf(String blockId, {String type = 'paragraph', Map<String, List<ValueVersionId>> fieldBaseVersions = const {}}) {
    return BlockSaveBase(
      blockId: blockId,
      type: type,
      content: [
        {'type': 'text', 'text': 'base $blockId'},
      ],
      props: const {'status': 'todo'},
      parentId: 'page-1',
      orderKey: 'a',
      fieldBaseVersions: fieldBaseVersions,
    );
  }

  BranchWalRecord sampleRecord() {
    return BranchWalRecord(
      branchId: 'page-1',
      base: [
        baseOf(
          'b1',
          fieldBaseVersions: {
            'content': [ValueVersionId.parse('aaaaaaaa-5555-4000-8000-000000000001--00000000-6666-4000-8000-00000000000a#3/0')],
            'props.status': [ValueVersionId.parse('aaaaaaaa-5555-4000-8000-000000000001--00000000-6666-4000-8000-00000000000a#3/1')],
            'placement': [ValueVersionId.parse('aaaaaaaa-5555-4000-8000-000000000001--00000000-6666-4000-8000-00000000000a#3/2')],
          },
        ),
        baseOf('b2', type: 'task'),
      ],
      current: [
        BlockSaveState(
          blockId: 'b1',
          type: 'paragraph',
          content: [
            {'type': 'text', 'text': 'edited'},
          ],
          props: const {'status': 'done', 'priority': null},
          deletedProps: const {'dead'},
          parentId: 'page-1',
          orderKey: 'a',
        ),
        BlockSaveState(blockId: 'b2', type: 'task', props: const {'status': 'doing'}, parentId: 'page-1', orderKey: 'b'),
      ],
      createdBlockIds: const {'c1', 'c2'},
      deletes: [
        DeleteIntent(blockId: 'd9', base: [ValueVersionId.parse('aaaaaaaa-5555-4000-8000-000000000001--00000000-6666-4000-8000-00000000000a#2/0')]),
      ],
    );
  }

  List<Map<String, Object?>> changesJson(UnsavedEditorBranch branch) => [for (final change in branch.save(txId: txId)) change.toJson()];

  group('BranchWalCodec —', () {
    test('encoding is byte-deterministic regardless of collection iteration order', () {
      const codec = BranchWalCodec();
      final record = sampleRecord();

      final baseA = codec.encodeBaseBlock(record.base.first);
      final shuffledBase = BlockSaveBase(
        blockId: record.base.first.blockId,
        type: record.base.first.type,
        content: record.base.first.content,
        props: Map.fromEntries(record.base.first.props.entries.toList().reversed),
        parentId: record.base.first.parentId,
        orderKey: record.base.first.orderKey,
        fieldBaseVersions: Map.fromEntries(record.base.first.fieldBaseVersions.entries.toList().reversed),
      );
      expect(codec.encodeBaseBlock(shuffledBase), baseA, reason: 'map order must not change stored bytes');

      final state = record.current.first;
      final reshuffled = BlockSaveState(
        blockId: state.blockId,
        type: state.type,
        content: state.content,
        props: Map.fromEntries(state.props.entries.toList().reversed),
        deletedProps: state.deletedProps.toList().reversed.toSet(),
        parentId: state.parentId,
        orderKey: state.orderKey,
      );
      expect(codec.encodeCurrentBlock(reshuffled), codec.encodeCurrentBlock(state));

      final delete = record.deletes.first;
      final reshuffledDelete = DeleteIntent(blockId: delete.blockId, base: delete.base.toList().reversed.toList());
      expect(codec.encodeDelete(reshuffledDelete), codec.encodeDelete(delete), reason: 'the delete base is stored sorted');

      expect(codec.encodeCreatedBlockIds(const ['c2', 'c1', 'c2']), ['c1', 'c2', 'c2']);
    });

    test('decode(encode(x)) preserves base versions, deletedProps, deletes, and presence semantics', () {
      const codec = BranchWalCodec();
      final record = sampleRecord();

      final base = codec.decodeBaseBlock(codec.encodeBaseBlock(record.base.first));
      expect(base.blockId, record.base.first.blockId);
      expect(jsonDeepEquals(base.content, record.base.first.content), isTrue);
      expect(jsonDeepEquals(base.props, record.base.first.props), isTrue);
      expect(base.fieldBaseVersions.length, 3);
      expect(base.fieldBaseVersions['props.status'], [ValueVersionId.parse('aaaaaaaa-5555-4000-8000-000000000001--00000000-6666-4000-8000-00000000000a#3/1')]);

      final state = codec.decodeCurrentBlock(codec.encodeCurrentBlock(record.current.first));
      expect(state.deletedProps, {'dead'});
      expect(state.props.containsKey('priority'), isTrue, reason: 'present null is distinct from an absent key');
      expect(state.props['priority'], isNull);

      final delete = codec.decodeDelete(codec.encodeDelete(record.deletes.first));
      expect(delete.blockId, 'd9');
      expect(delete.base, [ValueVersionId.parse('aaaaaaaa-5555-4000-8000-000000000001--00000000-6666-4000-8000-00000000000a#2/0')]);
    });
  });

  group('Branch WAL in writer state —', () {
    test('round-trip through a real database restores an equivalent branch that builds the same save', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      final record = sampleRecord();
      store.saveBranch(record);
      store.close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      final loaded = reopened.loadBranches();
      expect(loaded.records, hasLength(1));
      expect(loaded.failures, isEmpty);

      final restored = loaded.records.single.toEditorBranch();
      final original = record.toEditorBranch();
      expect(changesJson(restored).length, changesJson(original).length);
      expect(
        jsonDeepEquals(changesJson(restored), changesJson(original)),
        isTrue,
        reason: 'replay of the durable WAL must reproduce the original session save exactly, including created IDs',
      );
      expect(restored.createdBlockIds, original.createdBlockIds);
      expect(restored.current.first.deletedProps, original.current.first.deletedProps);
      expect(restored.base.first.fieldBaseVersions.length, 3);
    });

    test('updating and deleting branches is durable across restarts', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      store.saveBranch(sampleRecord());
      final updated = BranchWalRecord(
        branchId: 'page-1',
        base: [baseOf('b1')],
        current: [BlockSaveState(blockId: 'b1', type: 'paragraph', parentId: 'page-1', orderKey: 'a')],
      );
      store.saveBranch(updated);
      store.saveBranch(BranchWalRecord(branchId: 'page-2', base: const [], current: const []));
      store.deleteBranch('page-2');
      store.close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      final loaded = reopened.loadBranches();
      expect(loaded.records, hasLength(1));
      expect(loaded.failures, isEmpty);
      expect(loaded.records.single.branchId, 'page-1', reason: 'saveBranch replaces the branch atomically and deleteBranch drops it');
      expect(loaded.records.single.base, hasLength(1));
      expect(loaded.records.single.current.single.blockId, 'b1');
      expect(loaded.records.single.createdBlockIds, isEmpty);
      expect(loaded.records.single.deletes, isEmpty);
    });

    test('one corrupted branch is reported and does not block recovery of the others', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      store.saveBranch(sampleRecord());
      store.saveBranch(
        BranchWalRecord(
          branchId: 'page-2',
          base: [baseOf('x1')],
          current: [BlockSaveState(blockId: 'x1', type: 'paragraph', parentId: 'page-2', orderKey: 'a')],
        ),
      );
      store.close();

      // Corrupt one payload of page-2 directly at the SQLite layer.
      sqlite3.open(statePath)
        ..execute("UPDATE branch_current SET payload = X'FF' WHERE branch_id = 'page-2'")
        ..close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      final loaded = reopened.loadBranches();

      expect(loaded.records.map((record) => record.branchId), ['page-1']);
      expect(loaded.failures, hasLength(1));
      expect(loaded.failures.single.branchId, 'page-2');
      expect(loaded.failures.single.error, isNotNull);

      // The corrupted rows are preserved for the caller's recovery decision.
      final stillThere = reopened.loadBranches();
      expect(stillThere.failures, hasLength(1), reason: 'the store never deletes data it could not decode');
    });

    test('toEditorBranch accepts an injected SaveTransactionBuilder for vault schemas', () {
      const codec = BranchWalCodec();
      final record = sampleRecord();
      final builder = SaveTransactionBuilder();
      final restored = record.toEditorBranch(builder: builder);
      expect(restored.builder, same(builder), reason: 'restored saves must use the vault schema registry, not the standard one');

      // Without an injection the standard registry is used.
      expect(record.toEditorBranch().builder, isNot(same(builder)));
      expect(codec.encodeBaseBlock(record.base.first), isNotEmpty);
    });
  });
}
