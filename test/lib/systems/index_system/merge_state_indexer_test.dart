// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Merge-state indexer: the snapshot carries the live displayed block state
// with enough provenance for queries — stable IDs, parent/page, typed
// properties, references (occurrences, not second parents), tombstones,
// conflicts, blob availability, and view placements.

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/index_system/merge_state_indexer.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

void main() {
  final stream = StreamId.parse('11111111-2222-3333-4444-555555555555--aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');

  SyncTransaction tx(int seq, List<TxChange> changes, {List<TransactionId> parents = const []}) =>
      SyncTransaction(streamId: stream, seq: seq, hlcKey: '17000000010$seq-1-a1b2c3d4', parents: parents, changes: changes);

  test('indexer extracts displayed state: pages, parents, props, refs, text', () {
    final state = MergeState();
    final engine = SyncV3MergeEngine();
    final first = tx(1, [
      CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n', props: const {'title': 'Ideas'}),
    ]);
    final second = tx(
      2,
      [
        CreateBlockChange(
          blockId: 'para-1',
          type: 'paragraph',
          parentId: 'page-1',
          orderKey: 'a',
          content: const [
            {'type': 'text', 'text': 'hello'},
            {'type': 'ref', 'target': 'page-1'},
          ],
        ),
        CreateBlockChange(blockId: 'task-1', type: 'task', parentId: 'page-1', orderKey: 'b', props: const {'status': 'doing', 'start': '2026-12-10', 'priority': 3}),
      ],
      parents: [first.txId],
    );
    final txs = [first, second];
    for (final transaction in txs) {
      expect(engine.apply(state, transaction).status, ApplyStatus.applied);
    }

    final snapshot = MergeStateIndexer().build(state);
    final blocks = {for (final block in snapshot.blocks) block.blockId: block};
    expect(blocks['page-1']!.type, 'page');
    expect(blocks['page-1']!.pageId, 'page-1');
    expect(blocks['para-1']!.pageId, 'page-1');
    expect(blocks['para-1']!.parentId, 'page-1');
    expect(blocks['para-1']!.text, 'hello');
    expect(blocks['para-1']!.placementVersion, isNotNull);

    final refs = snapshot.references.where((ref) => ref.sourceBlockId == 'para-1').toList();
    expect(refs.single.kind, 'inline-ref');
    expect(refs.single.target, 'page-1');

    final props = {for (final prop in snapshot.properties.where((prop) => prop.blockId == 'task-1')) prop.key: prop};
    expect(props['status']!.value, 'doing');
    expect(props['status']!.version, isNotNull);
    expect(props['start']!.value, '2026-12-10');
    expect(props['priority']!.value, 3);
    expect(calendarDateOfProperty('start', props['start']!.value), '2026-12-10');
    expect(calendarDateOfProperty('note', '2026-12-10'), isNull, reason: 'only date-typed keys produce calendar dates');
  });

  test('indexer records reference-typed properties, tombstones, and conflicts', () {
    final state = MergeState(
      schemas: BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'assignee', policy: FieldMergePolicy.conflict, reference: true)],
      ),
    );
    final engine = SyncV3MergeEngine();
    final txs = [
      tx(1, [
        CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n'),
        CreateBlockChange(
          blockId: 'task-1',
          type: 'task',
          parentId: 'page-1',
          orderKey: 'a',
          content: const [
            {'type': 'text', 'text': 'do it'},
          ],
        ),
        CreateBlockChange(blockId: 'task-2', type: 'task', parentId: 'page-1', orderKey: 'b'),
      ]),
      tx(2, [
        FieldValueChange(blockId: 'task-1', field: 'props.assignee', base: const [], version: ValueVersionId(TransactionId(stream, 2), 0), value: 'task-2', policy: 'conflict'),
      ]),
      tx(3, [DeleteBlocksChange(blockId: 'task-2', base: const [], version: ValueVersionId(TransactionId(stream, 3), 0))]),
      tx(4, [
        FieldValueChange(
          blockId: 'task-1',
          field: 'content',
          base: [ValueVersionId(TransactionId(stream, 1), 1)],
          version: ValueVersionId(TransactionId(stream, 4), 0),
          value: const [
            {'type': 'text', 'text': 'edited concurrently'},
          ],
          policy: 'conflict',
        ),
      ]),
      tx(5, [
        FieldValueChange(
          blockId: 'task-1',
          field: 'content',
          base: [ValueVersionId(TransactionId(stream, 1), 1)],
          version: ValueVersionId(TransactionId(stream, 5), 0),
          value: const [
            {'type': 'text', 'text': 'edited the other way'},
          ],
          policy: 'conflict',
        ),
      ]),
      tx(6, [
        CreateBlockChange(
          blockId: 'task-3',
          type: 'task',
          parentId: 'page-1',
          orderKey: 'c',
          props: const {
            'viewPlacement:board': {'x': 1},
          },
        ),
      ]),
      tx(7, [
        FieldValueChange(blockId: 'task-3', field: 'props.assignee', base: const [], version: ValueVersionId(TransactionId(stream, 7), 0), value: 'page-1', policy: 'conflict'),
      ]),
      tx(8, [DeleteBlocksChange(blockId: 'task-3', base: const [], version: ValueVersionId(TransactionId(stream, 8), 0))]),
    ];
    txs[1] = tx(2, txs[1].changes, parents: [txs[0].txId]);
    txs[2] = tx(3, txs[2].changes, parents: [txs[1].txId]);
    txs[3] = tx(4, txs[3].changes, parents: [txs[2].txId]);
    txs[4] = tx(5, txs[4].changes, parents: [txs[3].txId]);
    txs[5] = tx(6, txs[5].changes, parents: [txs[4].txId]);
    txs[6] = tx(7, txs[6].changes, parents: [txs[5].txId]);
    txs[7] = tx(8, txs[7].changes, parents: [txs[6].txId]);
    for (final transaction in txs) {
      expect(engine.apply(state, transaction).status, ApplyStatus.applied);
    }

    final snapshot = MergeStateIndexer().build(state);
    expect(snapshot.references.any((ref) => ref.kind == 'property-ref' && ref.sourceBlockId == 'task-1' && ref.target == 'task-2'), isTrue);
    expect(snapshot.references.any((ref) => ref.sourceBlockId == 'task-3'), isFalse, reason: 'a retired block never produces references (property or inline)');
    expect(snapshot.viewPlacements.any((placement) => placement.blockId == 'task-3'), isFalse, reason: 'a retired block never produces view placements either');

    final tombstones = {for (final tombstone in snapshot.tombstones) tombstone.blockId: tombstone};
    expect(tombstones['task-2']!.retired, isTrue);
    expect(tombstones['task-3']!.retired, isTrue);
    expect(snapshot.blocks.firstWhere((block) => block.blockId == 'task-2').retired, isTrue);

    final fieldConflict = snapshot.conflicts.firstWhere((conflict) => conflict.kind == 'field');
    expect(fieldConflict.blockId, 'task-1');
    expect(fieldConflict.field, 'content');
    expect(fieldConflict.versionsJson, contains('edited concurrently'));
  });

  test('indexer extracts view placements and blob availability', () {
    final blobHash = 'a' * 64;
    final state = MergeState();
    final engine = SyncV3MergeEngine();
    final txs = [
      tx(1, [CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n')]),
      tx(2, [
        CreateBlockChange(
          blockId: 'note-1',
          type: 'paragraph',
          parentId: 'page-1',
          orderKey: 'a',
          props: const {
            'viewPlacement:board-main': {'x': 10, 'y': 20},
          },
          content: [
            {'type': 'text', 'text': 'attachment'},
            {'type': 'blob', 'algorithm': 'sha256', 'hash': blobHash, 'size': 5},
          ],
        ),
      ]),
    ];
    txs[1] = tx(2, txs[1].changes, parents: [txs[0].txId]);
    for (final transaction in txs) {
      expect(engine.apply(state, transaction).status, ApplyStatus.applied);
    }

    final snapshot = MergeStateIndexer().build(state, availableBlobs: {blobHash});
    expect(snapshot.viewPlacements.single.viewId, 'board-main');
    expect(snapshot.viewPlacements.single.blockId, 'note-1');
    expect(snapshot.blobs.single.hash, blobHash);
    expect(snapshot.blobs.single.available, isTrue);
    expect(snapshot.blobs.single.blockId, 'note-1');

    final unavailable = MergeStateIndexer().build(state);
    expect(unavailable.blobs.single.available, isFalse);
  });
}
