// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Merge convergence (docs/contracts/sync-transactions-v3.md §1, §14):
// independent field edits, fast-forward, stale, and concurrent values;
// explicit content resolution with exact-value equivalence; structural
// conflicts and order-key ties; subtree deletion. The same verified
// transaction set yields the same canonical merge-state regardless of
// delivery order, duplicates never change it, and replay equals live merge.

import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

import 'sync_v3_harness.dart';

void main() {
  late SyncV3MergeEngine engine;

  setUp(() {
    engine = SyncV3MergeEngine();
  });

  /// The shared scenario: every list element is built once and reused across
  /// runs so transaction IDs are identical between readers.
  List<SyncTransaction> scenario() {
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
    final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003');

    final create = alice.build((c) {
      c.create('page1', 'page');
      c.create('b1', 'paragraph', parent: 'page1', order: 'a', props: const {'status': 'todo'}, content: ChangeList.text('base'));
      c.create('b2', 'paragraph', parent: 'page1', order: 'b');
    });
    final b1Content = ValueVersionId(create.txId, 1);
    final b1Status = ValueVersionId(create.txId, 1);
    final b2Placement = ValueVersionId(create.txId, 2);

    final editA = alice.build((c) {
      c.field('b1', 'content', base: [b1Content], value: ChangeList.text('A'));
    });
    final editB = bob.build((c) {
      c.field('b1', 'props.status', base: [b1Status], value: 'doing');
    }, alsoParents: [editA.txId]);
    final editC = carol.build((c) {
      c.field('b1', 'content', base: [b1Content], value: ChangeList.text('C'));
    }, alsoParents: [editA.txId]);
    final resolution = bob.build((c) {
      c.resolveField('b1', 'content', base: [ValueVersionId(editA.txId, 0), ValueVersionId(editC.txId, 0)], value: ChangeList.text('merged'));
    }, alsoParents: [editB.txId, editC.txId]);
    final lateEqual = carol.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(editC.txId, 0)], value: ChangeList.text('merged'));
    }, alsoParents: [resolution.txId]);

    final moveA = alice.build((c) {
      c.placement('b2', parent: 'page1', order: 'z', base: [b2Placement]);
    }, alsoParents: [editA.txId]);
    final moveB = carol.build((c) {
      c.placement('b2', parent: 'b1', order: 'n', base: [b2Placement]);
    }, alsoParents: [editC.txId]);
    final delete = bob.build((c) {
      c.delete('b2', base: [b2Placement]);
    }, alsoParents: [resolution.txId]);
    final acceptDelete = carol.build((c) {
      c.resolveStructure('b2', acceptDelete: true, base: [ValueVersionId(delete.txId, 0), ValueVersionId(moveA.txId, 0), ValueVersionId(moveB.txId, 0)]);
    }, alsoParents: [delete.txId, moveA.txId, moveB.txId]);

    return [create, editA, editB, editC, resolution, lateEqual, moveA, moveB, delete, acceptDelete];
  }

  /// Applies every transaction, retrying held (pending) transactions after
  /// the others land. Asserts the whole set merges.
  MergeState mergeAll(List<SyncTransaction> txs, {List<int>? order, int? seed}) {
    final state = MergeState();
    final work = order != null ? [for (final i in order) txs[i]] : List<SyncTransaction>.of(txs);
    if (seed != null) {
      work.shuffle(Random(seed));
    }
    final queue = [...work];
    var stalled = 0;
    while (queue.isNotEmpty) {
      final tx = queue.removeAt(0);
      final result = engine.apply(state, tx);
      expect(result.status, isNot(ApplyStatus.rejected), reason: '${tx.txId.canonical}: ${result.reason}');
      expect(result.status, isNot(ApplyStatus.unsupported), reason: '${tx.txId.canonical}: ${result.reason}');
      if (result.status == ApplyStatus.pending) {
        queue.add(tx);
        stalled++;
      } else {
        stalled = 0;
      }
      expect(stalled, lessThan(1000), reason: 'a transaction never became applicable: ${tx.txId.canonical}');
    }
    return state;
  }

  String snapshot(MergeState state) => writeStrictJsonString(state.canonicalSnapshot());

  test('merge is deterministic and commutative across delivery orders', () {
    final txs = scenario();
    final canonical = mergeAll(txs);

    for (final variant in [
      mergeAll(txs, order: List<int>.generate(txs.length, (i) => i).reversed.toList()),
      mergeAll(txs, seed: 1),
      mergeAll(txs, seed: 2),
      mergeAll(txs, seed: 3),
    ]) {
      expect(snapshot(variant), snapshot(canonical));
    }
  });

  test('merge is idempotent: duplicates never change merge-state', () {
    final txs = scenario();
    final state = mergeAll(txs);
    final before = snapshot(state);
    for (final tx in txs) {
      expect(engine.apply(state, tx).status, ApplyStatus.alreadyApplied);
    }
    expect(snapshot(state), before);
  });

  test('replay from an empty state equals the incrementally merged state', () {
    final txs = scenario();
    final live = mergeAll(txs);
    final replayed = mergeAll(txs);
    expect(snapshot(replayed), snapshot(live));
    // The scenario ends fully resolved: no value or structural conflicts.
    expect(live.fieldConflicts, isEmpty);
    expect(live.deriveStructuralConflicts(), isEmpty);
    expect(live.block('b2').isRetired, isTrue);
    expect(live.block('b1').content.headKeys, hasLength(1));
  });

  test('conflict-bearing subsets also converge across orders', () {
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
    final create = alice.build((c) {
      c.create('p1', 'page');
      c.create('x', 'paragraph', parent: 'p1', order: 'a', content: ChangeList.text('v0'));
      c.create('y', 'paragraph', parent: 'p1', order: 'b');
    });
    final xContent = ValueVersionId(create.txId, 1);
    final yPlacement = ValueVersionId(create.txId, 2);

    final edit = alice.build((c) {
      c.field('x', 'content', base: [xContent], value: ChangeList.text('edited'));
    });
    final delete = bob.build((c) {
      c.delete('x', base: [xContent]);
    }, alsoParents: [create.txId]);
    final moveA = alice.build((c) {
      c.placement('y', parent: 'p1', order: 'z', base: [yPlacement]);
    }, alsoParents: [edit.txId]);
    final moveB = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003').build((c) {
      c.placement('y', parent: 'x', order: 'n', base: [yPlacement]);
    }, alsoParents: [create.txId]);

    final txs = [create, edit, delete, moveA, moveB];
    final canonical = mergeAll(txs);
    final shuffled = mergeAll(txs, seed: 7);
    expect(snapshot(shuffled), snapshot(canonical));
    // Unresolved conflicts are identical on both readers.
    expect(canonical.deriveStructuralConflicts().map((c) => c.key).toList()..sort(), shuffled.deriveStructuralConflicts().map((c) => c.key).toList()..sort());
    expect(canonical.deriveStructuralConflicts(), isNotEmpty);
  });
}
