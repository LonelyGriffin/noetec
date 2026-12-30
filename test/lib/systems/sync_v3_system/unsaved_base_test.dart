// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Unsaved editing base: an unsaved branch stays attached to the saved
// versions it started from; incoming saved changes never rebase it; a save
// builds its transaction from the original base, so independent fields merge,
// equal concurrent values become equivalent, and differing concurrent values
// conflict (openspec/reference/sync-transactions-v3.md §5, §5.1;
// openspec/specs/page-editing/spec.md "Unsaved editing base").

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';

import 'sync_v3_harness.dart';

void main() {
  late MergeEngine engine;

  setUp(() {
    engine = MergeEngine();
  });

  ({MergeState state, TxFactory alice, TxFactory bob, SyncTransaction create}) setupSavedBlock() {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('b1', 'paragraph', props: const {'status': 'todo'}, content: ChangeList.text('base content'));
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    return (state: state, alice: alice, bob: TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002'), create: create);
  }

  UnsavedEditorBranch captureBranch(MergeState state) {
    return UnsavedEditorBranch(base: [BlockSaveBase.captureFrom(state, 'b1')]);
  }

  test('a remote update does not rebase the unsaved branch', () {
    final fixture = setupSavedBlock();
    final branch = captureBranch(fixture.state);
    final baseContentVersions = branch.base.single.baseFor('content');

    // Remote fast-forwards the content.
    final remote = fixture.alice.build((c) {
      c.field('b1', 'content', base: baseContentVersions, value: ChangeList.text('remote content'));
    });
    expect(engine.apply(fixture.state, remote).status, ApplyStatus.applied);

    // The branch still references the original base versions.
    expect(branch.base.single.baseFor('content'), baseContentVersions);
    expect(branch.base.single.baseFor('content'), isNot([ValueVersionId(remote.txId, 0)]));
  });

  test('save from the original base: independent fields merge, differing content conflicts', () {
    final fixture = setupSavedBlock();
    final branch = captureBranch(fixture.state);

    // The user edits content and a property on the unsaved branch.
    branch.upsert(BlockSaveState(blockId: 'b1', type: 'paragraph', content: ChangeList.text('local edit'), props: const {'status': 'doing'}, orderKey: 'n'));

    // Remote updates the content concurrently.
    final remote = fixture.alice.build((c) {
      c.field('b1', 'content', base: branch.base.single.baseFor('content'), value: ChangeList.text('remote content'));
    });
    expect(engine.apply(fixture.state, remote).status, ApplyStatus.applied);

    // The save is built from the ORIGINAL base: only the two changed fields
    // get changes, and their bases are the original base versions.
    final save = fixture.bob.build((c) => c.changes.addAll(branch.save(txId: c.txId)), alsoParents: [fixture.create.txId]);
    final contentChange = save.changes.whereType<FieldValueChange>().firstWhere((change) => change.field == 'content');
    final statusChange = save.changes.whereType<FieldValueChange>().firstWhere((change) => change.field == 'props.status');
    expect(save.changes, hasLength(2));
    expect(contentChange.base.map((v) => v.canonical), branch.base.single.baseFor('content').map((v) => v.canonical));
    expect(statusChange.base.map((v) => v.canonical), branch.base.single.baseFor('props.status').map((v) => v.canonical));

    expect(engine.apply(fixture.state, save).status, ApplyStatus.applied);

    // The property merges without conflict; the content conflicts with the
    // remote value and both versions remain available.
    final block = fixture.state.block('b1');
    expect(block.prop('status').headKeys, [ValueVersionId(save.txId, 1).canonical]);
    expect(block.content.headKeys, hasLength(2));
    expect(fixture.state.fieldConflicts, hasLength(1));
    expect(fixture.state.fieldConflicts.single.field, 'content');
  });

  test('save from the original base with an exactly equal concurrent value becomes equivalent', () {
    final fixture = setupSavedBlock();
    final branch = captureBranch(fixture.state);
    branch.upsert(BlockSaveState(blockId: 'b1', type: 'paragraph', content: ChangeList.text('same words'), orderKey: 'n'));

    final remote = fixture.alice.build((c) {
      c.field('b1', 'content', base: branch.base.single.baseFor('content'), value: ChangeList.text('same words'));
    });
    expect(engine.apply(fixture.state, remote).status, ApplyStatus.applied);

    final save = fixture.bob.build((c) => c.changes.addAll(branch.save(txId: c.txId)), alsoParents: [fixture.create.txId]);
    expect(engine.apply(fixture.state, save).status, ApplyStatus.applied);

    final content = fixture.state.block('b1').content;
    expect(content.headKeys, hasLength(1));
    expect(content.equivalence.equivalent(ValueVersionId(remote.txId, 0).canonical, ValueVersionId(save.txId, 0).canonical), isTrue);
    expect(fixture.state.fieldConflicts, isEmpty);
  });

  test('unchanged fields of the saved block do not overwrite the remote value', () {
    final fixture = setupSavedBlock();
    final branch = captureBranch(fixture.state);

    // Remote changes only the property; the branch changes only the content.
    final remote = fixture.alice.build((c) {
      c.field('b1', 'props.status', base: branch.base.single.baseFor('props.status'), value: 'done');
    });
    expect(engine.apply(fixture.state, remote).status, ApplyStatus.applied);

    branch.upsert(BlockSaveState(blockId: 'b1', type: 'paragraph', content: ChangeList.text('local content'), props: const {'status': 'todo'}, orderKey: 'n'));
    final save = fixture.bob.build((c) => c.changes.addAll(branch.save(txId: c.txId)), alsoParents: [fixture.create.txId]);
    expect(engine.apply(fixture.state, save).status, ApplyStatus.applied);

    final block = fixture.state.block('b1');
    expect(block.prop('status').headKeys, [ValueVersionId(remote.txId, 0).canonical], reason: 'the unchanged local property must not overwrite the remote value');
    expect(block.content.headKeys, [ValueVersionId(save.txId, 0).canonical]);
    expect(fixture.state.fieldConflicts, isEmpty);
  });

  test('captureFrom refuses to capture a save base over an unresolved conflict', () {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('b1', 'paragraph', content: ChangeList.text('base'));
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    final editA = alice.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(create.txId, 0)], value: ChangeList.text('A'));
    });
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
    final editB = bob.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(create.txId, 0)], value: ChangeList.text('B'));
    }, alsoParents: [create.txId]);
    engine.apply(state, editA);
    engine.apply(state, editB);

    expect(() => BlockSaveBase.captureFrom(state, 'b1'), throwsStateError, reason: 'content has competing versions; resolve first');

    final resolution = alice.build((c) {
      c.resolveField('b1', 'content', base: [ValueVersionId(editA.txId, 0), ValueVersionId(editB.txId, 0)], value: ChangeList.text('merged'));
    }, alsoParents: [editB.txId]);
    expect(engine.apply(state, resolution).status, ApplyStatus.applied);
    final base = BlockSaveBase.captureFrom(state, 'b1');
    expect(base.baseFor('content'), [ValueVersionId(resolution.txId, 0)]);
  });

  test('a deleted property enters the editor base as absent with its deletion version kept', () {
    final fixture = setupSavedBlock();
    // Delete the status property and capture the base afterwards.
    final deleteProp = fixture.alice.build((c) {
      c.deleteProperty('b1', 'status', base: fixture.state.block('b1').prop('status').headKeys.map(ValueVersionId.parse).toList());
    });
    expect(engine.apply(fixture.state, deleteProp).status, ApplyStatus.applied);

    final base = BlockSaveBase.captureFrom(fixture.state, 'b1');
    expect(base.props.containsKey('status'), isFalse, reason: 'a deleted property is absent from the editor base');
    expect(base.baseFor('props.status'), [ValueVersionId(deleteProp.txId, 0)], reason: 'but its deletion version is kept as the base');

    // Repeating the delete of an absent property is a no-op.
    final builder = SaveTransactionBuilder();
    final repeat = builder.buildChanges(
      txId: TransactionId.parse('bbbbbbbb-0000-4000-8000-000000000002--00000000-1111-4000-8000-000000000002#1'),
      base: [base],
      current: [BlockSaveState(blockId: 'b1', type: 'paragraph', content: ChangeList.text('base content'), orderKey: 'n')],
    );
    expect(repeat.whereType<DeletePropertyChange>(), isEmpty);
    expect(repeat, isEmpty);

    // Re-creating the property bases on the deletion version.
    final recreate = builder.buildChanges(
      txId: TransactionId.parse('bbbbbbbb-0000-4000-8000-000000000002--00000000-1111-4000-8000-000000000002#2'),
      base: [base],
      current: [
        BlockSaveState(blockId: 'b1', type: 'paragraph', content: ChangeList.text('base content'), props: const {'status': 'doing'}, orderKey: 'n'),
      ],
    );
    final change = recreate.single as FieldValueChange;
    expect(change.base, [ValueVersionId(deleteProp.txId, 0)]);
    expect(change.value, 'doing');
  });

  test('created block IDs are part of the branch data and replay deterministically', () {
    final fixture = setupSavedBlock();
    final branch = captureBranch(fixture.state);
    branch.createdBlockIds.addAll({'new1', 'new2'});
    branch.upsert(BlockSaveState(blockId: 'new1', type: 'paragraph', content: ChangeList.text('one'), parentId: 'b1', orderKey: 'a'));
    branch.upsert(BlockSaveState(blockId: 'new2', type: 'paragraph', content: ChangeList.text('two'), parentId: 'new1', orderKey: 'a'));

    final save = fixture.bob.build((c) => c.changes.addAll(branch.save(txId: c.txId)), alsoParents: [fixture.create.txId]);
    expect(engine.apply(fixture.state, save).status, ApplyStatus.applied);
    expect(fixture.state.block('new1').placement.headKeys, hasLength(1));
    expect(fixture.state.block('new2').placement.headKeys, hasLength(1));
    expect(fixture.state.displayedParent('new2'), 'new1');

    // Replaying the same actions from the same branch yields the same state.
    final fixture2 = setupSavedBlock();
    final branch2 = captureBranch(fixture2.state);
    branch2.createdBlockIds.addAll({'new1', 'new2'});
    branch2.upsert(BlockSaveState(blockId: 'new1', type: 'paragraph', content: ChangeList.text('one'), parentId: 'b1', orderKey: 'a'));
    branch2.upsert(BlockSaveState(blockId: 'new2', type: 'paragraph', content: ChangeList.text('two'), parentId: 'new1', orderKey: 'a'));
    final save2 = fixture2.bob.build((c) => c.changes.addAll(branch2.save(txId: c.txId)), alsoParents: [fixture2.create.txId]);
    expect(engine.apply(fixture2.state, save2).status, ApplyStatus.applied);
    expect(fixture2.state.canonicalSnapshot().toString(), fixture.state.canonicalSnapshot().toString());
  });
}
