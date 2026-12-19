// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Global identity collisions (docs/contracts/sync-transactions-v3.md §4):
// different creation state for the same global ID never produces a winner.
// The ID is isolated from the normal tree and reads, every creation state is
// retained deterministically, work before or after the collision is retained
// (never silently applied to an arbitrary winner), and every reader derives
// the same canonical merge-state regardless of delivery order.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';

import 'sync_v3_harness.dart';

void main() {
  late SyncV3MergeEngine engine;

  setUp(() {
    engine = SyncV3MergeEngine();
  });

  String snapshotOf(MergeState state) => writeStrictJsonString(state.canonicalSnapshot());

  ({MergeState state, TxFactory alice, TxFactory bob, SyncTransaction createA, SyncTransaction edit, SyncTransaction createB}) scenario({required bool editBeforeCollision}) {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final createA = alice.build((c) {
      c.create('page1', 'page');
      c.create('b1', 'paragraph', parent: 'page1', order: 'a', content: ChangeList.text('created by A'));
    });
    expect(engine.apply(state, createA).status, ApplyStatus.applied);

    final edit = alice.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(createA.txId, 1)], value: ChangeList.text('edit after creation'));
    });
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
    final createB = bob.build((c) {
      c.create('b1', 'task', parent: 'page1', order: 'a');
    }, alsoParents: [createA.txId]);

    if (editBeforeCollision) {
      expect(engine.apply(state, edit).status, ApplyStatus.applied);
      expect(engine.apply(state, createB).status, ApplyStatus.applied);
    } else {
      expect(engine.apply(state, createB).status, ApplyStatus.applied);
      expect(engine.apply(state, edit).status, ApplyStatus.applied);
    }
    return (state: state, alice: alice, bob: bob, createA: createA, edit: edit, createB: createB);
  }

  void expectIsolated(({MergeState state, TxFactory alice, TxFactory bob, SyncTransaction createA, SyncTransaction edit, SyncTransaction createB}) fixture) {
    final state = fixture.state;
    final block = state.block('b1');
    // No winner: the block is isolated from normal reads.
    expect(block.identityConflicted, isTrue);
    expect(state.displayedParent('b1'), isNull);
    expect(engine.orderedChildren(state, 'page1'), isEmpty);
    // No live field state is exposed for the conflicted ID.
    expect(block.type.versions, isEmpty);
    expect(block.content.versions, isEmpty);
    expect(block.placement.versions, isEmpty);
    // Every creation state is retained.
    final conflict = state.identityConflicts['b1']!;
    expect(conflict.candidates, hasLength(2));
    expect(conflict.candidates.any((c) => c['type'] == 'paragraph'), isTrue);
    expect(conflict.candidates.any((c) => c['type'] == 'task'), isTrue);
    // The edit is retained in the conflict record in both delivery orders —
    // never silently applied to an arbitrary winner.
    expect(conflict.retained['content']?.keys, containsAll([ValueVersionId(fixture.edit.txId, 0).canonical]));
    // The rest of the vault is untouched.
    expect(state.block('page1').identityConflicted, isFalse);
    expect(state.identityConflicts.length, 1);
  }

  test('identity collision with the edit before the collision: the ID is isolated, no winner', () {
    final fixture = scenario(editBeforeCollision: true);
    expectIsolated(fixture);
  });

  test('identity collision with the edit after the collision: identical isolation and retention', () {
    final fixture = scenario(editBeforeCollision: false);
    expectIsolated(fixture);
  });

  test('identity collision converges to the same canonical merge-state in both orders', () {
    final first = scenario(editBeforeCollision: true);
    final second = scenario(editBeforeCollision: false);
    expect(snapshotOf(first.state), snapshotOf(second.state));
  });

  test('later changes to a conflicted ID are retained, and resolutions are rejected until recovery', () {
    final fixture = scenario(editBeforeCollision: true);
    final later = fixture.bob.build((c) {
      c.field('b1', 'props.status', base: const [], value: 'doing');
    }, alsoParents: [fixture.createB.txId]);
    expect(engine.apply(fixture.state, later).status, ApplyStatus.applied);
    expect(fixture.state.block('b1').props, isEmpty, reason: 'nothing is applied to the isolated ID');
    expect(fixture.state.identityConflicts['b1']!.retained['props.status']?.keys, contains(ValueVersionId(later.txId, 0).canonical));

    final delete = fixture.bob.build((c) {
      c.delete('b1', base: const []);
    }, alsoParents: [later.txId]);
    expect(engine.apply(fixture.state, delete).status, ApplyStatus.applied);
    // The deletion still applies as retirement history for the isolated ID.
    expect(fixture.state.block('b1').tombstone, isNotNull);
    expect(fixture.state.block('b1').retired, isTrue);
    expect(fixture.state.identityConflicts['b1']!.retained['@delete'], isNotNull);

    final resolution = fixture.alice.build((c) {
      c.resolveStructure('b1', acceptDelete: true, base: const []);
    }, alsoParents: [fixture.createB.txId]);
    expect(engine.apply(fixture.state, resolution).status, ApplyStatus.rejected);

    // The editor cannot capture a save base from a conflicted block.
    expect(() => BlockSaveBase.captureFrom(fixture.state, 'b1'), throwsStateError);
  });

  test('deletion around an identity collision converges in both orders', () {
    String run({required bool deleteFirst}) {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
      final createA = alice.build((c) {
        c.create('page1', 'page');
        c.create('b1', 'paragraph', parent: 'page1', order: 'a', content: ChangeList.text('v0'));
      });
      expect(engine.apply(state, createA).status, ApplyStatus.applied);
      final b1Placement = ValueVersionId(createA.txId, 1);

      final delete = alice.build((c) {
        c.delete('b1', base: [b1Placement]);
      });
      final createB = bob.build((c) {
        c.create('b1', 'task', parent: 'page1', order: 'a');
      }, alsoParents: [createA.txId]);

      final first = deleteFirst ? delete : createB;
      final second = deleteFirst ? createB : delete;
      expect(engine.apply(state, first).merged, isTrue);
      expect(engine.apply(state, second).merged, isTrue);
      return snapshotOf(state);
    }

    expect(run(deleteFirst: true), run(deleteFirst: false));
  });

  test('an idempotent duplicate creation of a retired ID stays retired and is not a resurrection', () {
    final fixture = scenario(editBeforeCollision: false);
    // Identical creation state re-applied after the collision is an
    // idempotent duplicate, not a third candidate and not a resurrection.
    final duplicate = fixture.alice.build((c) {
      c.create('b1', 'paragraph', parent: 'page1', order: 'a', content: ChangeList.text('created by A'));
    });
    expect(engine.apply(fixture.state, duplicate).status, ApplyStatus.applied);
    expect(fixture.state.identityConflicts['b1']!.candidates, hasLength(2));
    expect(fixture.state.block('b1').identityConflicted, isTrue);
  });
}
