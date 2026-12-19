// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Save-transaction building (docs/contracts/sync-transactions-v3.md §5–§6,
// STORAGE_REDESIGN_PLAN.md §7): only changed fields receive changes and new
// versions; creations carry their captured IDs; property absent/present/
// deleted stay distinct; copies get fresh IDs with only typed references
// remapped.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';

void main() {
  final txId = TransactionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#7');

  List<Map<String, Object?>> richText(String value) => [
    {'type': 'text', 'text': value},
  ];

  /// Sentinel distinguishing "argument omitted" from an explicit `null`.

  BlockSaveBase baseBlock() => BlockSaveBase(
    blockId: 'b1',
    type: 'paragraph',
    content: richText('base'),
    props: const {'status': 'todo', 'priority': 3},
    parentId: 'page1',
    orderKey: 'n',
    fieldBaseVersions: {
      'type': [ValueVersionIdHolder.v0],
      'content': [ValueVersionIdHolder.v1],
      'props.status': [ValueVersionIdHolder.v2],
      'props.priority': [ValueVersionIdHolder.v3],
      'placement': [ValueVersionIdHolder.v4],
    },
  );

  BlockSaveState currentBlock({
    String? type,
    Object? content,
    bool keepBaseContent = true,
    Map<String, Object?> props = const {'status': 'todo', 'priority': 3},
    Set<String> deletedProps = const {},
    String? parentId = 'page1',
    String orderKey = 'n',
  }) {
    return BlockSaveState(
      blockId: 'b1',
      type: type ?? 'paragraph',
      content: keepBaseContent ? richText('base') : content,
      props: props,
      deletedProps: deletedProps,
      parentId: parentId,
      orderKey: orderKey,
    );
  }

  test('only fields that actually changed receive changes', () {
    final builder = SaveTransactionBuilder();
    final changes = builder.buildChanges(
      txId: txId,
      base: [baseBlock()],
      current: [currentBlock(content: richText('edited'), keepBaseContent: false)],
    );

    expect(changes, hasLength(1));
    final change = changes.single as FieldValueChange;
    expect(change.field, 'content');
    expect(change.version, ValueVersionId(txId, 0));
    expect(change.base.map((v) => v.canonical), [ValueVersionIdHolder.v1.canonical]);
  });

  test('an unchanged block produces no changes', () {
    final builder = SaveTransactionBuilder();
    final changes = builder.buildChanges(txId: txId, base: [baseBlock()], current: [currentBlock()]);
    expect(changes, isEmpty);
  });

  test('type, property deletion, and placement changes are extracted with their own bases', () {
    final builder = SaveTransactionBuilder();
    final changes = builder.buildChanges(
      txId: txId,
      base: [baseBlock()],
      current: [
        currentBlock(type: 'task', props: const {'status': 'todo'}, deletedProps: const {'priority'}, parentId: 'page2', orderKey: 'a'),
      ],
    );

    expect(changes.map((c) => c.kind), ['field', 'deleteProperty', 'placement']);
    final typeChange = changes[0] as FieldValueChange;
    final deleteChange = changes[1] as DeletePropertyChange;
    final placementChange = changes[2] as PlacementChange;
    expect(typeChange.field, 'type');
    expect(typeChange.base.single, ValueVersionIdHolder.v0);
    expect(deleteChange.key, 'priority');
    expect(deleteChange.base.single, ValueVersionIdHolder.v3);
    expect(placementChange.parentId, 'page2');
    expect(placementChange.base.single, ValueVersionIdHolder.v4);
  });

  test('absent, present null, and deleted properties are distinct (§6)', () {
    final builder = SaveTransactionBuilder();
    // Absent stays absent without an explicit deletion.
    final absent = builder.buildChanges(
      txId: txId,
      base: [baseBlock()],
      current: [
        currentBlock(props: const {'status': 'todo'}),
      ],
    );
    expect(absent, isEmpty, reason: 'a property that stays absent produces no change');

    // Present null is a clearing value, not a deletion.
    final cleared = builder.buildChanges(
      txId: txId,
      base: [baseBlock()],
      current: [
        currentBlock(props: const {'status': 'todo', 'priority': null}),
      ],
    );
    expect(cleared, hasLength(1));
    final clearChange = cleared.single as FieldValueChange;
    expect(clearChange.field, 'props.priority');
    expect(clearChange.value, isNull);

    // A deletion change is separate from clearing.
    final deleted = builder.buildChanges(
      txId: txId,
      base: [baseBlock()],
      current: [
        currentBlock(props: const {'status': null}, deletedProps: const {'priority'}),
      ],
    );
    expect(deleted.map((c) => c.kind), unorderedEquals(['field', 'deleteProperty']));

    // A property cannot be present and deleted at once.
    expect(
      () => builder.buildChanges(
        txId: txId,
        base: [baseBlock()],
        current: [
          currentBlock(props: const {'status': 'todo'}, deletedProps: const {'status'}),
        ],
      ),
      throwsArgumentError,
    );
  });

  test('created blocks become creations with their captured IDs in one transaction', () {
    final builder = SaveTransactionBuilder();
    final changes = builder.buildChanges(
      txId: txId,
      base: [baseBlock()],
      current: [
        currentBlock(),
        BlockSaveState(blockId: 'n1', type: 'paragraph', parentId: 'b1', orderKey: 'a'),
        BlockSaveState(blockId: 'n2', type: 'paragraph', parentId: 'n1', orderKey: 'a'),
      ],
      createdBlockIds: {'n1', 'n2'},
    );

    final creations = changes.whereType<CreateBlockChange>().toList();
    expect(creations.map((c) => c.blockId), ['n1', 'n2']);
    expect(creations.first.parentId, 'b1');
    expect(creations.last.parentId, 'n1');
    expect(changes.whereType<FieldValueChange>(), isEmpty);
  });

  test('deletions are independent per block and sorted by block ID', () {
    final builder = SaveTransactionBuilder();
    final changes = builder.buildChanges(
      txId: txId,
      base: const [],
      current: const [],
      deletes: [
        DeleteIntent(blockId: 'd2', base: [ValueVersionIdHolder.v1]),
        DeleteIntent(blockId: 'd1', base: [ValueVersionIdHolder.v0]),
      ],
    );

    expect(changes, hasLength(2));
    final deletes = changes.cast<DeleteBlocksChange>();
    expect(deletes.map((d) => d.blockId), ['d1', 'd2']);
    expect(deletes.first.base.single, ValueVersionIdHolder.v0);
    for (final delete in deletes) {
      expect(delete.toJson().keys, unorderedEquals(['kind', 'block', 'base', 'version']), reason: 'a subtree delete is N independent changes, not one shared payload');
    }
  });

  test('copy assigns fresh IDs and remaps only typed references', () {
    final blocks = [
      BlockSaveState(
        blockId: 'src',
        type: 'paragraph',
        content: [
          {'type': 'text', 'text': 'see '},
          {'type': 'ref', 'target': 'src'},
          {'type': 'ref', 'target': 'child'},
          {'type': 'ref', 'target': 'outside'},
        ],
        props: const {'owner': 'src', 'note': 'keep'},
        parentId: 'page1',
        orderKey: 'n',
      ),
      BlockSaveState(
        blockId: 'child',
        type: 'paragraph',
        content: [
          {'type': 'ref', 'target': 'src'},
        ],
        props: const {'link': 'src'},
        parentId: 'src',
        orderKey: 'a',
      ),
    ];

    var next = 0;
    // No reference schemas registered: only inline refs are remapped; the
    // string properties stay verbatim.
    final plain = CopyIdAssignment.remap(blocks: blocks, newId: () => 'copy-${next++}');
    final plainSrc = plain.blocks.firstWhere((b) => b.blockId == 'copy-0');
    final plainChild = plain.blocks.firstWhere((b) => b.blockId == 'copy-1');
    expect(plainChild.parentId, 'copy-0');
    expect((plainChild.content! as List).first, {'type': 'ref', 'target': 'copy-0'});
    expect(plainSrc.props['owner'], 'src', reason: 'arbitrary user strings are never interpreted as references');
    expect(plainChild.props['link'], 'src');

    // With a typed reference schema, the reference property is remapped.
    final schemas = BlockSchemaRegistry(
      properties: const [PropertySchema(key: 'link', policy: FieldMergePolicy.conflict, reference: true)],
    );
    final typed = CopyIdAssignment.remap(blocks: blocks, newId: () => 'copy-${next++}', schemas: schemas);
    final typedChild = typed.blocks.firstWhere((b) => b.blockId == 'copy-3');
    expect(typedChild.props['link'], 'copy-2');
    expect(typed.blocks.firstWhere((b) => b.blockId == 'copy-2').props['owner'], 'src');

    final typedSrcContent = typed.blocks.firstWhere((b) => b.blockId == 'copy-2').content! as List;
    expect(typedSrcContent[1], {'type': 'ref', 'target': 'copy-2'});
    expect(typedSrcContent[2], {'type': 'ref', 'target': 'copy-3'});
    expect(typedSrcContent[3], {'type': 'ref', 'target': 'outside'}, reason: 'references outside the copy stay unchanged');
  });

  test('BlockSaveState.fromBlock uses the shared inline schema', () {
    final block = PageBlock(id: 'b1', type: 'paragraph', segments: [InlineValue.text('hello')], props: const {'status': 'doing'});
    final state = BlockSaveState.fromBlock(block, parentId: 'page1', orderKey: 'n');
    expect(state.content, [
      {'type': 'text', 'text': 'hello'},
    ]);
    expect(state.props, {'status': 'doing'});
    expect(state.parentId, 'page1');
  });
}

/// Fixed versions so base references stay readable.
abstract final class ValueVersionIdHolder {
  static final v0 = ValueVersionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/0');
  static final v1 = ValueVersionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/1');
  static final v2 = ValueVersionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/2');
  static final v3 = ValueVersionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/3');
  static final v4 = ValueVersionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/4');
}
