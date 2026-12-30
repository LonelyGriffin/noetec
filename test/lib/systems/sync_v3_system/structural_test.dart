// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Structural merge: versioned placements with fractional order keys,
// concurrent placements with exact-value equivalence, cycles with a
// deterministic displayed fallback, independent per-block deletions,
// delete/modify, delete/move, new children in deleted subtrees, and explicit
// structural resolutions (openspec/reference/sync-transactions-v3.md §4, §7). No
// winner is ever picked by arrival order; conflicts and displayed reads are
// derived deterministically from merge-state.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

import 'sync_v3_harness.dart';

void main() {
  late MergeEngine engine;

  setUp(() {
    engine = MergeEngine();
  });

  ({MergeState state, ValueVersionId pageCreated, ValueVersionId c1Placement, ValueVersionId c2Placement, TxFactory alice, TxFactory bob}) setupTree() {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('page1', 'page');
      c.create('c1', 'paragraph', parent: 'page1', order: 'a');
      c.create('c2', 'paragraph', parent: 'page1', order: 'm');
      c.create('c3', 'paragraph', parent: 'page1', order: 'z');
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    return (
      state: state,
      pageCreated: ValueVersionId(create.txId, 0),
      c1Placement: ValueVersionId(create.txId, 1),
      c2Placement: ValueVersionId(create.txId, 2),
      alice: alice,
      bob: TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002'),
    );
  }

  String snapshotOf(MergeState state) => writeStrictJsonString(state.canonicalSnapshot());

  test('sibling order is deterministic: fractional keys, ties broken by transaction ID', () {
    final fixture = setupTree();
    expect(engine.orderedChildren(fixture.state, 'page1'), ['c1', 'c2', 'c3']);

    // Equal order keys on different blocks are not a conflict (§7).
    final tie = fixture.alice.build((c) {
      c.create('t1', 'paragraph', parent: 'page1', order: 'm');
    });
    expect(engine.apply(fixture.state, tie).status, ApplyStatus.applied);
    final children = engine.orderedChildren(fixture.state, 'page1');
    expect(children, hasLength(4));
    expect(children.indexOf('c2') < children.indexOf('t1'), isTrue, reason: 'equal keys tie-break by placement transaction ID');
    expect(fixture.state.deriveStructuralConflicts(), isEmpty);
  });

  test('concurrent placements of one block derive one structural conflict on every reader', () {
    List<({MergeState state, ValueVersionId c1Placement})> runBothOrders() {
      final results = <({MergeState state, ValueVersionId c1Placement})>[];
      for (final bobFirst in [false, true]) {
        final fixture = setupTree();
        final moveA = fixture.alice.build((c) {
          c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
        });
        final moveB = fixture.bob.build((c) {
          c.placement('c1', parent: 'page1', order: 't', base: [fixture.c1Placement]);
        }, alsoParents: [fixture.c1Placement.transactionId]);
        engine.apply(fixture.state, bobFirst ? moveB : moveA);
        final second = engine.apply(fixture.state, bobFirst ? moveA : moveB);
        expect(second.merged, isTrue, reason: second.reason);
        results.add((state: fixture.state, c1Placement: fixture.c1Placement));
      }
      return results;
    }

    final runs = runBothOrders();
    final conflictsA = runs[0].state.deriveStructuralConflicts();
    final conflictsB = runs[1].state.deriveStructuralConflicts();
    expect(conflictsA, hasLength(1));
    expect(conflictsA.single.kind, StructuralConflictKind.concurrentPlacement);
    expect(conflictsA.single.blockId, 'c1');
    // Same conflict, same candidates, same displayed base and displayed reads
    // on both readers.
    expect(conflictsA.single.key, conflictsB.single.key);
    expect(conflictsA.single.commonBaseKey, runs[0].c1Placement.canonical);
    expect(runs[0].state.displayedParent('c1'), 'page1');
    expect(runs[1].state.displayedParent('c1'), 'page1');
    expect(engine.orderedChildren(runs[0].state, 'page1'), engine.orderedChildren(runs[1].state, 'page1'));
    expect(snapshotOf(runs[0].state), snapshotOf(runs[1].state));
  });

  test('placement equivalence unions only exactly equal placements: A and B in conflict, C equal to A', () {
    final fixture = setupTree();
    final moveA = fixture.alice.build((c) {
      c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
    });
    final moveB = fixture.bob.build((c) {
      c.placement('c1', parent: 'page1', order: 't', base: [fixture.c1Placement]);
    }, alsoParents: [fixture.c1Placement.transactionId]);
    final moveC = fixture.bob.build((c) {
      c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
    }, alsoParents: [fixture.c1Placement.transactionId]);
    engine.apply(fixture.state, moveA);
    engine.apply(fixture.state, moveB);
    expect(fixture.state.block('c1').placement.headKeys, hasLength(2));
    expect(engine.apply(fixture.state, moveC).status, ApplyStatus.applied);

    final placement = fixture.state.block('c1').placement;
    // C equals A: A and C are equivalent; B stays a separate competing head.
    expect(placement.headKeys, hasLength(2));
    expect(placement.equivalence.equivalent(ValueVersionId(moveA.txId, 0).canonical, ValueVersionId(moveC.txId, 0).canonical), isTrue);
    expect(placement.equivalence.equivalent(ValueVersionId(moveA.txId, 0).canonical, ValueVersionId(moveB.txId, 0).canonical), isFalse);
    expect(fixture.state.deriveStructuralConflicts(), hasLength(1));
  });

  test('explicit structural resolution covers all versions and clears the conflict', () {
    final fixture = setupTree();
    final moveA = fixture.alice.build((c) {
      c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
    });
    final moveB = fixture.bob.build((c) {
      c.placement('c1', parent: 'page1', order: 't', base: [fixture.c1Placement]);
    }, alsoParents: [fixture.c1Placement.transactionId]);
    engine.apply(fixture.state, moveA);
    engine.apply(fixture.state, moveB);
    expect(fixture.state.deriveStructuralConflicts(), hasLength(1));

    final aVersion = ValueVersionId(moveA.txId, 0);
    final bVersion = ValueVersionId(moveB.txId, 0);
    final resolution = fixture.alice.build((c) {
      c.resolveStructure('c1', parent: 'page1', order: 'b', base: [aVersion, bVersion]);
    }, alsoParents: [moveB.txId]);
    expect(engine.apply(fixture.state, resolution).status, ApplyStatus.applied);
    expect(fixture.state.deriveStructuralConflicts(), isEmpty);
    expect(fixture.state.displayedParent('c1'), 'page1');
    expect(engine.orderedChildren(fixture.state, 'page1'), ['c1', 'c2', 'c3']);

    // A resolution whose base does not cover every candidate is rejected.
    final fixture2 = setupTree();
    final moveA2 = fixture2.alice.build((c) {
      c.placement('c1', parent: 'c2', order: 'n', base: [fixture2.c1Placement]);
    });
    final moveB2 = fixture2.bob.build((c) {
      c.placement('c1', parent: 'page1', order: 't', base: [fixture2.c1Placement]);
    }, alsoParents: [fixture2.c1Placement.transactionId]);
    engine.apply(fixture2.state, moveA2);
    engine.apply(fixture2.state, moveB2);
    final incomplete = fixture2.alice.build((c) {
      c.resolveStructure('c1', parent: 'page1', order: 'b', base: [ValueVersionId(moveA2.txId, 0)]);
    });
    expect(engine.apply(fixture2.state, incomplete).status, ApplyStatus.rejected);
    expect(fixture2.state.deriveStructuralConflicts(), hasLength(1));
  });

  test('an ordinary placement change whose base covers a structural conflict is rejected; only an explicit resolution applies (§7)', () {
    final fixture = setupTree();
    final moveA = fixture.alice.build((c) {
      c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
    });
    final moveB = fixture.bob.build((c) {
      c.placement('c1', parent: 'page1', order: 't', base: [fixture.c1Placement]);
    }, alsoParents: [fixture.c1Placement.transactionId]);
    engine.apply(fixture.state, moveA);
    engine.apply(fixture.state, moveB);
    expect(fixture.state.deriveStructuralConflicts(), hasLength(1));

    // An ordinary move whose base happens to cover every competing version
    // is NOT a user resolution: §7 requires the explicit resolveStructure
    // change, exactly like an ordinary field change over a content conflict.
    final aVersion = ValueVersionId(moveA.txId, 0);
    final bVersion = ValueVersionId(moveB.txId, 0);
    final ordinaryCovering = fixture.alice.build((c) {
      c.placement('c1', parent: 'page1', order: 'b', base: [aVersion, bVersion]);
    }, alsoParents: [moveB.txId]);
    final rejected = engine.apply(fixture.state, ordinaryCovering);
    expect(rejected.status, ApplyStatus.rejected);
    expect(rejected.reason, contains('resolveStructure'));
    expect(fixture.state.deriveStructuralConflicts(), hasLength(1));

    // The explicit resolution with the same covered base applies and
    // clears the conflict. (Built on bob's chain: the rejected ordinary
    // change must not become a missing parent of the resolution.)
    final explicit = fixture.bob.build((c) {
      c.resolveStructure('c1', parent: 'page1', order: 'b', base: [aVersion, bVersion]);
    }, alsoParents: [moveA.txId]);
    expect(engine.apply(fixture.state, explicit).status, ApplyStatus.applied);
    expect(fixture.state.deriveStructuralConflicts(), isEmpty);
    expect(fixture.state.displayedParent('c1'), 'page1');
  });

  test('identical concurrent placements are equivalent, not a conflict', () {
    final fixture = setupTree();
    final moveA = fixture.alice.build((c) {
      c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
    });
    final moveB = fixture.bob.build((c) {
      c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
    }, alsoParents: [fixture.c1Placement.transactionId]);
    engine.apply(fixture.state, moveA);
    engine.apply(fixture.state, moveB);
    expect(fixture.state.deriveStructuralConflicts(), isEmpty);
    expect(fixture.state.displayedParent('c1'), 'c2');
  });

  test('a placement that would create a cycle derives cycle conflicts and the same displayed state on every reader', () {
    List<MergeState> runBothOrders() {
      final results = <MergeState>[];
      for (final bobFirst in [false, true]) {
        final fixture = setupTree();
        final moveA = fixture.alice.build((c) {
          c.placement('c1', parent: 'c2', order: 'n', base: [fixture.c1Placement]);
        });
        final moveB = fixture.bob.build((c) {
          c.placement('c2', parent: 'c1', order: 'n', base: [fixture.c2Placement]);
        }, alsoParents: [fixture.c2Placement.transactionId]);
        engine.apply(fixture.state, bobFirst ? moveB : moveA);
        final second = engine.apply(fixture.state, bobFirst ? moveA : moveB);
        expect(second.merged, isTrue, reason: second.reason);
        results.add(fixture.state);
      }
      return results;
    }

    final states = runBothOrders();
    for (final state in states) {
      final cycles = state.deriveStructuralConflicts().where((c) => c.kind == StructuralConflictKind.cycle).toList();
      // Both participating placements are reported: one conflict per
      // participating version, identical on every reader.
      expect(cycles, hasLength(2), reason: 'both cycle participants are reported');
      expect(cycles.map((c) => c.blockId), unorderedEquals(['c1', 'c2']));
      // The displayed state falls back to the common pre-cycle base (§7).
      expect(state.displayedParent('c1'), 'page1');
      expect(state.displayedParent('c2'), 'page1');
      expect(engine.orderedChildren(state, 'page1'), ['c1', 'c2', 'c3']);
    }
    expect(snapshotOf(states[0]), snapshotOf(states[1]));
    final keysA = states[0].deriveStructuralConflicts().map((c) => c.key).toList()..sort();
    final keysB = states[1].deriveStructuralConflicts().map((c) => c.key).toList()..sort();
    expect(keysA, keysB);
  });

  test('delete of a leaf retires exactly the one block and IDs are not reused', () {
    final fixture = setupTree();
    final delete = fixture.alice.build((c) {
      c.delete('c3', base: [fixture.c2Placement, ValueVersionId(fixture.c2Placement.transactionId, 3)]);
    });
    expect(engine.apply(fixture.state, delete).status, ApplyStatus.applied);
    expect(fixture.state.block('c3').isRetired, isTrue);
    expect(engine.orderedChildren(fixture.state, 'page1'), ['c1', 'c2']);
    // The tombstone is permanent history with the current outcome.
    expect(fixture.state.block('c3').tombstone!.deleteVersion, isNotNull);

    // A repeated identical deletion is an idempotent duplicate (§4).
    final repeat = fixture.alice.build((c) {
      c.delete('c3', base: [fixture.c2Placement, ValueVersionId(fixture.c2Placement.transactionId, 3)]);
    });
    expect(engine.apply(fixture.state, repeat).status, ApplyStatus.applied);

    // Re-creating the retired ID with identical state is an idempotent
    // duplicate, not a resurrection; different state is an identity conflict.
    final recreate = fixture.alice.build((c) {
      c.create('c3', 'paragraph', parent: 'page1', order: 'z');
    });
    expect(engine.apply(fixture.state, recreate).status, ApplyStatus.applied);
    expect(fixture.state.block('c3').isRetired, isTrue);

    final colliding = TxFactory('dddddddd-2222-4000-8000-000000000004', '00000000-1111-4000-8000-000000000009').build((c) {
      c.create('c3', 'task', parent: 'page1', order: 'z');
    }, alsoParents: [fixture.c1Placement.transactionId]);
    expect(engine.apply(fixture.state, colliding).status, ApplyStatus.applied);
    expect(fixture.state.identityConflicts['c3'], isNotNull);
    expect(fixture.state.identityConflicts['c3']!.candidates, hasLength(2));
  });

  test('an independent delete retires only its block: a concurrent new child is not silently deleted', () {
    List<MergeState> runBothOrders() {
      final results = <MergeState>[];
      for (final bobFirst in [false, true]) {
        final fixture = setupTree();
        final delete = fixture.bob.build((c) {
          c.delete('c2', base: [fixture.c2Placement]);
        }, alsoParents: [fixture.c1Placement.transactionId]);
        final newChild = fixture.alice.build((c) {
          c.create('c4', 'paragraph', parent: 'c2', order: 'n');
        });
        engine.apply(fixture.state, bobFirst ? newChild : delete);
        final second = engine.apply(fixture.state, bobFirst ? delete : newChild);
        expect(second.merged, isTrue, reason: second.reason);
        results.add(fixture.state);
      }
      return results;
    }

    final states = runBothOrders();
    for (final state in states) {
      expect(state.block('c2').isRetired, isTrue);
      // The concurrent child stays live: never silently retired.
      expect(state.block('c4').isRetired, isFalse);
      final conflicts = state.deriveStructuralConflicts();
      expect(conflicts, hasLength(1));
      expect(conflicts.single.kind, StructuralConflictKind.newChildInDeletedSubtree);
      expect(conflicts.single.blockId, 'c4');
      expect(conflicts.single.versions, hasLength(2));
    }
    expect(snapshotOf(states[0]), snapshotOf(states[1]));

    // Keep-alive resolution restores only the child, not the deleted parent.
    final fixture = setupTree();
    final delete = fixture.bob.build((c) {
      c.delete('c2', base: [fixture.c2Placement]);
    }, alsoParents: [fixture.c1Placement.transactionId]);
    final newChild = fixture.alice.build((c) {
      c.create('c4', 'paragraph', parent: 'c2', order: 'n');
    });
    engine.apply(fixture.state, newChild);
    engine.apply(fixture.state, delete);
    final resolution = fixture.alice.build((c) {
      c.resolveStructure('c4', parent: 'page1', order: 'q', base: [for (final v in fixture.state.deriveStructuralConflicts().single.versions) ValueVersionId.parse(v)]);
    }, alsoParents: [delete.txId]);
    expect(engine.apply(fixture.state, resolution).status, ApplyStatus.applied);
    expect(fixture.state.block('c4').isRetired, isFalse);
    expect(fixture.state.displayedParent('c4'), 'page1');
    // The parent stays retired; the deletion history stays permanent.
    expect(fixture.state.block('c2').isRetired, isTrue);
    expect(fixture.state.block('c2').tombstone, isNotNull);
    expect(fixture.state.deriveStructuralConflicts(), isEmpty);
  });

  test('acceptDelete resolution confirms only the resolved block and clears its conflict', () {
    final fixture = setupTree();
    final createdC3 = ValueVersionId(fixture.c1Placement.transactionId, 3);
    final edit = fixture.alice.build((c) {
      // The initial version of a field has an empty base (§6).
      c.field('c3', 'content', base: const [], value: ChangeList.text('concurrent edit'));
    });
    final delete = fixture.bob.build((c) {
      c.delete('c3', base: [createdC3]);
    }, alsoParents: [fixture.c1Placement.transactionId]);
    engine.apply(fixture.state, edit);
    engine.apply(fixture.state, delete);
    final conflict = fixture.state.deriveStructuralConflicts().single;

    final resolution = fixture.alice.build((c) {
      c.resolveStructure('c3', acceptDelete: true, base: [for (final v in conflict.versions) ValueVersionId.parse(v)]);
    }, alsoParents: [delete.txId]);
    expect(engine.apply(fixture.state, resolution).status, ApplyStatus.applied);
    expect(fixture.state.deriveStructuralConflicts(), isEmpty);
    // The tombstone stays in the permanent history with the resolution base
    // merged in (the delete and the retained edit stay covered), and the
    // retained concurrent version is preserved (§13).
    expect(fixture.state.block('c3').isRetired, isTrue);
    expect(fixture.state.block('c3').tombstone!.base.map((b) => b.canonical), contains(ValueVersionId(delete.txId, 0).canonical));
    expect(fixture.state.block('c3').tombstone!.base.map((b) => b.canonical), contains(ValueVersionId(edit.txId, 0).canonical));
    expect(fixture.state.block('c3').content.versions.keys, contains(ValueVersionId(edit.txId, 0).canonical));
  });

  test('delete/move: a concurrent move into a deleted subtree derives the same delete/move conflict on every reader', () {
    List<MergeState> runBothOrders() {
      final results = <MergeState>[];
      for (final bobFirst in [false, true]) {
        final fixture = setupTree();
        final createdC1 = fixture.c1Placement;
        final delete = fixture.bob.build((c) {
          c.delete('c2', base: [fixture.c2Placement]);
        }, alsoParents: [fixture.c1Placement.transactionId]);
        final move = fixture.alice.build((c) {
          c.placement('c1', parent: 'c2', order: 'n', base: [createdC1]);
        });
        engine.apply(fixture.state, bobFirst ? move : delete);
        final second = engine.apply(fixture.state, bobFirst ? delete : move);
        expect(second.merged, isTrue, reason: second.reason);
        results.add(fixture.state);
      }
      return results;
    }

    final states = runBothOrders();
    for (final state in states) {
      // The moved block stays live; the move into the deleted subtree is a
      // conflict, never a silent deletion or attachment.
      expect(state.block('c1').isRetired, isFalse);
      expect(state.block('c2').isRetired, isTrue);
      final conflicts = state.deriveStructuralConflicts().where((c) => c.kind == StructuralConflictKind.deleteMove).toList();
      expect(conflicts, hasLength(1));
      expect(conflicts.single.blockId, 'c1');
    }
    expect(snapshotOf(states[0]), snapshotOf(states[1]));
  });

  test('delete/modify: concurrent work inside the retired set is retained as a conflict, never silently deleted', () {
    List<MergeState> runBothOrders() {
      final results = <MergeState>[];
      for (final bobFirst in [false, true]) {
        final fixture = setupTree();
        final createdC3 = ValueVersionId(fixture.c1Placement.transactionId, 3);
        final edit = fixture.alice.build((c) {
          c.field('c3', 'content', base: const [], value: ChangeList.text('concurrent edit'));
        });
        final delete = fixture.bob.build((c) {
          c.delete('c3', base: [createdC3]);
        }, alsoParents: [fixture.c1Placement.transactionId]);
        engine.apply(fixture.state, bobFirst ? delete : edit);
        final second = engine.apply(fixture.state, bobFirst ? edit : delete);
        expect(second.merged, isTrue, reason: second.reason);
        results.add(fixture.state);
      }
      return results;
    }

    final states = runBothOrders();
    for (final state in states) {
      expect(state.block('c3').isRetired, isTrue);
      final conflicts = state.deriveStructuralConflicts().where((c) => c.kind == StructuralConflictKind.deleteModify).toList();
      expect(conflicts, hasLength(1));
      // The concurrent edit version is retained inside the conflict.
      expect(conflicts.single.versions, hasLength(2));
    }
    expect(snapshotOf(states[0]), snapshotOf(states[1]));
  });

  test('derived conflicts are sorted by key: two independent cycles converge in reversed order', () {
    List<MergeState> runBothOrders() {
      final results = <MergeState>[];
      for (final reversed in [false, true]) {
        final state = MergeState();
        final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
        final create = alice.build((c) {
          c.create('p1', 'page');
          c.create('a1', 'paragraph', parent: 'p1', order: 'a');
          c.create('b1', 'paragraph', parent: 'p1', order: 'b');
          c.create('p2', 'page');
          c.create('a2', 'paragraph', parent: 'p2', order: 'a');
          c.create('b2', 'paragraph', parent: 'p2', order: 'b');
        });
        expect(engine.apply(state, create).status, ApplyStatus.applied);
        final a1p = ValueVersionId(create.txId, 1);
        final b1p = ValueVersionId(create.txId, 2);
        final a2p = ValueVersionId(create.txId, 4);
        final b2p = ValueVersionId(create.txId, 5);
        final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
        final m1 = alice.build((c) {
          c.placement('a1', parent: 'b1', order: 'n', base: [a1p]);
        });
        final m2 = bob.build((c) {
          c.placement('b1', parent: 'a1', order: 'n', base: [b1p]);
        }, alsoParents: [m1.txId]);
        final m3 = alice.build((c) {
          c.placement('a2', parent: 'b2', order: 'n', base: [a2p]);
        });
        final m4 = bob.build((c) {
          c.placement('b2', parent: 'a2', order: 'n', base: [b2p]);
        }, alsoParents: [m3.txId]);
        final txs = [m1, m2, m3, m4];
        // Interleave the two independent cycle scenarios while keeping every
        // causal edge (m1 before m3 on Alice's stream; m2 after m1; m4 after
        // m3).
        final ordered = reversed ? [m1, m3, m2, m4] : txs;
        for (final tx in ordered) {
          expect(engine.apply(state, tx).merged, isTrue, reason: tx.txId.canonical);
        }
        results.add(state);
      }
      return results;
    }

    final states = runBothOrders();
    for (final state in states) {
      final keys = state.deriveStructuralConflicts().map((c) => c.key).toList();
      expect(keys, hasLength(4), reason: 'two cycles, both participants each');
      final sorted = [...keys]..sort();
      expect(keys, sorted, reason: 'derived conflicts are sorted by key');
    }
    expect(snapshotOf(states[0]), snapshotOf(states[1]));
  });

  test('deleting a subtree is N independent delete changes in one transaction', () {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('p', 'page');
      c.create('x', 'paragraph', parent: 'p', order: 'a');
      c.create('y', 'paragraph', parent: 'x', order: 'a');
      c.create('z', 'paragraph', parent: 'y', order: 'a');
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);

    // One delete change per block; atomicity comes from the transaction.
    final delete = alice.build((c) {
      c.delete('x', base: [ValueVersionId(create.txId, 1)]);
      c.delete('y', base: [ValueVersionId(create.txId, 2)]);
      c.delete('z', base: [ValueVersionId(create.txId, 3)]);
    });
    expect(engine.apply(state, delete).status, ApplyStatus.applied);

    final deletes = delete.changes.whereType<DeleteBlocksChange>().toList();
    expect(deletes, hasLength(3));
    for (final change in deletes) {
      expect(change.toJson().keys, unorderedEquals(['kind', 'block', 'base', 'version']), reason: 'no shared descendants or retired set anywhere in the payload');
    }
    for (final id in ['x', 'y', 'z']) {
      expect(state.block(id).isRetired, isTrue);
      expect(state.block(id).tombstone!.blockId, id, reason: 'each retired block carries its own tombstone');
    }
    expect(state.deriveStructuralConflicts(), isEmpty);
  });

  test('an independent delete ignores concurrent structure it never saw: both delivery orders converge', () {
    // x starts under p. The deleter (who has not seen the move) deletes p
    // only; a concurrent move takes x out of the subtree. The delete must be
    // accepted in BOTH delivery orders with the same resulting state and no
    // fabricated conflict.
    List<MergeState> runBothOrders() {
      final results = <MergeState>[];
      for (final moveFirst in [false, true]) {
        final state = MergeState();
        final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
        final create = alice.build((c) {
          c.create('page1', 'page');
          c.create('p', 'paragraph', parent: 'page1', order: 'a');
          c.create('x', 'paragraph', parent: 'p', order: 'a');
        });
        expect(engine.apply(state, create).status, ApplyStatus.applied);
        final pPlacement = ValueVersionId(create.txId, 1);
        final xPlacement = ValueVersionId(create.txId, 2);

        final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
        final delete = bob.build((c) {
          c.delete('p', base: [pPlacement]);
        }, alsoParents: [create.txId]);
        final move = alice.build((c) {
          c.placement('x', parent: 'page1', order: 'b', base: [xPlacement]);
        });
        engine.apply(state, moveFirst ? move : delete);
        final second = engine.apply(state, moveFirst ? delete : move);
        expect(second.merged, isTrue, reason: second.reason);
        results.add(state);
      }
      return results;
    }

    final states = runBothOrders();
    for (final state in states) {
      // The delete retires exactly the block it named; the concurrent move is
      // unaffected and no delete/move conflict is fabricated.
      expect(state.block('p').isRetired, isTrue);
      expect(state.block('x').isRetired, isFalse);
      expect(state.displayedParent('x'), 'page1');
      expect(state.deriveStructuralConflicts(), isEmpty);
    }
    expect(snapshotOf(states[0]), snapshotOf(states[1]));
  });

  test('overlapping concurrent deletes converge deterministically and idempotently', () {
    ({String snapshot, String yBase, String yDeleteVersion, String yDeleteVersions}) run({required bool d1First}) {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
      final create = alice.build((c) {
        c.create('p', 'page');
        c.create('x', 'paragraph', parent: 'p', order: 'a');
        c.create('y', 'paragraph', parent: 'x', order: 'a');
        c.create('z', 'paragraph', parent: 'y', order: 'a');
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      final xP = ValueVersionId(create.txId, 1);
      final yP = ValueVersionId(create.txId, 2);
      final zP = ValueVersionId(create.txId, 3);

      // Bob moves y (so his delete bases on a different placement version)
      // and then deletes y and z; Alice deletes the whole subtree.
      final move = bob.build((c) {
        c.placement('y', parent: 'x', order: 'b', base: [yP]);
      }, alsoParents: [create.txId]);
      expect(engine.apply(state, move).status, ApplyStatus.applied);
      final yMoved = ValueVersionId(move.txId, 0);

      final d1 = alice.build((c) {
        c.delete('x', base: [xP]);
        c.delete('y', base: [yP]);
        c.delete('z', base: [zP]);
      });
      final d2 = bob.build((c) {
        c.delete('y', base: [yMoved]);
        c.delete('z', base: [zP]);
      });

      final first = d1First ? d1 : d2;
      final second = d1First ? d2 : d1;
      expect(engine.apply(state, first).merged, isTrue);
      expect(engine.apply(state, second).merged, isTrue, reason: 'overlapping deletes are idempotent, not rejected');
      expect(engine.apply(state, first).status, ApplyStatus.alreadyApplied, reason: 're-application never changes state');
      for (final id in ['x', 'y', 'z']) {
        expect(state.block(id).isRetired, isTrue);
      }
      return (
        snapshot: snapshotOf(state),
        yBase: [for (final b in state.block('y').tombstone!.base) b.canonical].join(','),
        yDeleteVersion: state.block('y').tombstone!.deleteVersion.canonical,
        yDeleteVersions: [for (final d in state.block('y').tombstone!.deleteVersions) d.canonical].join(','),
      );
    }

    final a = run(d1First: true);
    final b = run(d1First: false);
    expect(a.snapshot, b.snapshot);
    // The surviving tombstone is chosen by a symmetric rule (the smaller
    // delete version wins, the bases union), never by delivery order.
    expect(a.yDeleteVersion, b.yDeleteVersion);
    expect(a.yDeleteVersion, startsWith('aaaaaaaa-'), reason: "alice's delete version (lexicographically smaller) wins on both readers");
    expect(a.yBase, b.yBase);
    expect(a.yBase, contains('bbbbbbbb'), reason: "the loser's base version is merged into the winner's base");
    // Every competing delete version survives the merge on both readers.
    expect(a.yDeleteVersions, b.yDeleteVersions);
    expect(a.yDeleteVersions, contains('aaaaaaaa-'));
    expect(a.yDeleteVersions, contains('bbbbbbbb'));
  });

  test('keep-alive resolution of one block does not resurrect its retired siblings', () {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
    final create = alice.build((c) {
      c.create('p', 'page');
      c.create('x', 'paragraph', parent: 'p', order: 'a');
      c.create('y', 'paragraph', parent: 'x', order: 'a');
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    final xPlacement = ValueVersionId(create.txId, 1);

    final edit = alice.build((c) {
      c.field('x', 'content', base: const [], value: ChangeList.text('concurrent edit'));
    });
    final delete = bob.build((c) {
      c.delete('x', base: [xPlacement]);
      c.delete('y', base: [ValueVersionId(create.txId, 2)]);
    }, alsoParents: [create.txId]);
    expect(engine.apply(state, edit).status, ApplyStatus.applied);
    expect(engine.apply(state, delete).status, ApplyStatus.applied);

    final conflict = state.deriveStructuralConflicts().single;
    final resolution = alice.build((c) {
      c.resolveStructure('x', parent: 'p', order: 'a', base: [for (final v in conflict.versions) ValueVersionId.parse(v)]);
    }, alsoParents: [delete.txId]);
    expect(engine.apply(state, resolution).status, ApplyStatus.applied);
    expect(state.block('x').retired, isFalse);
    expect(state.block('x').tombstone, isNotNull, reason: 'permanent deletion history stays');
    expect(state.block('y').retired, isTrue, reason: 'the sibling keeps its own deletion outcome');
  });

  test('a keep-alive resolution concurrent with a second delete converges on both delivery orders', () {
    // Reviewer scenario: create; bob edits; alice deletes (v1); carol
    // concurrently deletes (v2). A keep-alive resolution must cover EVERY
    // competing delete version. The naive resolution is accepted in the
    // order where it arrives before v2 and rejected in the order where v2
    // is already known — either way the follow-up full resolution leaves
    // both readers in the same state.
    MergeState runOrder({required bool deleteBeforeResolution}) {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
      final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003');
      final create = alice.build((c) {
        c.create('p', 'page');
        c.create('x', 'paragraph', parent: 'p', order: 'a');
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      final xP = ValueVersionId(create.txId, 1);

      final edit = bob.build((c) {
        c.field('x', 'content', base: const [], value: ChangeList.text('concurrent edit'));
      }, alsoParents: [create.txId]);
      final v1 = alice.build((c) {
        c.delete('x', base: [xP]);
      });
      final v2 = carol.build((c) {
        c.delete('x', base: [xP]);
      }, alsoParents: [create.txId]);
      final eVersion = ValueVersionId(edit.txId, 0);
      final v1Version = ValueVersionId(v1.txId, 0);
      final v2Version = ValueVersionId(v2.txId, 0);

      // The naive keep-alive covers only the delete and the edit it saw.
      final partial = alice.build((c) {
        c.resolveStructure('x', parent: 'p', order: 'a', base: [v1Version, eVersion]);
      }, alsoParents: [edit.txId]);

      if (deleteBeforeResolution) {
        // v2 lands before the resolution: the partial resolution does not
        // cover it and is rejected; the retirement stays contested.
        for (final tx in [v2, edit, v1]) {
          expect(engine.apply(state, tx).status, ApplyStatus.applied);
        }
        final rejected = engine.apply(state, partial);
        expect(rejected.status, ApplyStatus.rejected, reason: 'the resolution must cover every competing delete version');
        expect(state.block('x').isRetired, isTrue);
        expect(state.deriveStructuralConflicts(), isNotEmpty);
      } else {
        // The resolution lands first (only v1 competes so far) and applies;
        // the late v2 keeps the retirement contested instead of silently
        // re-retiring or being lost from the tombstone.
        for (final tx in [edit, v1, partial]) {
          expect(engine.apply(state, tx).status, ApplyStatus.applied);
        }
        expect(state.block('x').isRetired, isFalse);
        expect(engine.apply(state, v2).status, ApplyStatus.applied);
        expect(state.block('x').isRetired, isTrue);
        final conflicts = state.deriveStructuralConflicts();
        expect(conflicts, hasLength(1));
        expect(conflicts.single.versions, containsAll([v1Version.canonical, v2Version.canonical]));
      }

      // The full resolution covers both deletes and the edit on every reader.
      final full = carol.build((c) {
        c.resolveStructure('x', parent: 'p', order: 'a', base: [v1Version, v2Version, eVersion]);
      }, alsoParents: [v1.txId, edit.txId]);
      expect(engine.apply(state, full).status, ApplyStatus.applied);
      expect(state.block('x').isRetired, isFalse);
      expect(state.deriveStructuralConflicts(), isEmpty);
      expect(state.block('x').tombstone!.deleteVersions.map((d) => d.canonical), containsAll([v1Version.canonical, v2Version.canonical]));
      return state;
    }

    final orderA = runOrder(deleteBeforeResolution: true);
    final orderB = runOrder(deleteBeforeResolution: false);
    // Semantic convergence of the final state: the applied transaction sets
    // legitimately differ (the naive resolution is accepted on one order and
    // rejected on the other), so placement VERSION HISTORY differs; the
    // outcome — alive block, no conflicts, same permanent deletion record,
    // same displayed structure — is identical.
    for (final state in [orderA, orderB]) {
      expect(state.block('x').isRetired, isFalse);
      expect(state.deriveStructuralConflicts(), isEmpty);
      expect(state.displayedParent('x'), 'p');
      expect(engine.orderedChildren(state, 'p'), ['x']);
    }
    expect(
      orderA.block('x').tombstone!.deleteVersions.map((d) => d.canonical),
      orderB.block('x').tombstone!.deleteVersions.map((d) => d.canonical),
      reason: 'the permanent deletion record is identical on both readers',
    );
    expect(
      orderA.block('x').tombstone!.base.map((b) => b.canonical),
      orderB.block('x').tombstone!.base.map((b) => b.canonical),
      reason: 'both resolutions covered every competing delete and the edit',
    );
  });

  test('the primary delete version is the numerically smallest: #2 beats #10, not the lexical order', () {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('p', 'page');
      c.create('x', 'paragraph', parent: 'p', order: 'a');
      c.create('y', 'paragraph', parent: 'p', order: 'b');
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    final xP = ValueVersionId(create.txId, 1);

    final v2 = alice.build((c) {
      c.delete('x', base: [xP]);
    });
    expect(engine.apply(state, v2).status, ApplyStatus.applied);
    // Fill the stream so the second delete lands at seq 10; its canonical
    // string sorts BEFORE "#2" lexically, after it numerically.
    var prevContent = const <ValueVersionId>[];
    for (var seq = 3; seq <= 9; seq++) {
      final filler = alice.build((c) {
        c.field('y', 'content', base: prevContent, value: ChangeList.text('filler $seq'));
      });
      expect(engine.apply(state, filler).status, ApplyStatus.applied);
      prevContent = [ValueVersionId(filler.txId, 0)];
    }
    final v10 = alice.build((c) {
      c.delete('x', base: [xP]);
    });

    expect('${v2.txId.canonical}/0'.compareTo('${v10.txId.canonical}/0'), greaterThan(0), reason: 'lexical canonical order is inverted for these versions');
    expect(engine.apply(state, v10).status, ApplyStatus.applied);

    final tombstone = state.block('x').tombstone!;
    expect(tombstone.deleteVersions.map((d) => d.canonical), [ValueVersionId(v2.txId, 0).canonical, ValueVersionId(v10.txId, 0).canonical]);
    expect(tombstone.deleteVersion, ValueVersionId(v2.txId, 0), reason: 'the numeric order (#2 < #10) picks the primary, not the lexical one');
  });

  test('a cross-stream change causally after a delete is rejected as targeting a retired block', () {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
    final create = alice.build((c) {
      c.create('p', 'page');
      c.create('x', 'paragraph', parent: 'p', order: 'a');
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    final xPlacement = ValueVersionId(create.txId, 1);
    final delete = alice.build((c) => c.delete('x', base: [xPlacement]));
    expect(engine.apply(state, delete).status, ApplyStatus.applied);

    final edit = bob.build(
      (c) => c.field('x', 'content', base: const [], value: ChangeList.text('knowing edit')),
      alsoParents: [delete.txId],
    );
    expect(engine.apply(state, edit).status, ApplyStatus.rejected, reason: 'bob listed the delete as a causal parent, so the retirement precedes his edit');

    final move = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000003').build(
      (c) => c.placement('x', parent: 'p', order: 'b', base: [xPlacement]),
      alsoParents: [delete.txId],
    );
    expect(engine.apply(state, move).status, ApplyStatus.rejected);

    final createUnder = TxFactory(
      'bbbbbbbb-0000-4000-8000-000000000002',
      '00000000-1111-4000-8000-000000000004',
    ).build((c) => c.create('child', 'paragraph', parent: 'x'), alsoParents: [delete.txId]);
    expect(engine.apply(state, createUnder).status, ApplyStatus.rejected);

    final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000005');
    final concurrentEdit = carol.build((c) => c.field('x', 'content', base: const [], value: ChangeList.text('concurrent')));
    expect(engine.apply(state, concurrentEdit).status, ApplyStatus.applied);
    final keepAlive = carol.build(
      (c) => c.resolveStructure('x', parent: 'p', order: 'a', base: [ValueVersionId(delete.txId, 0), ValueVersionId(concurrentEdit.txId, 0)]),
      alsoParents: [delete.txId],
    );
    expect(engine.apply(state, keepAlive).status, ApplyStatus.applied);
    final afterRestore = carol.build((c) => c.delete('x', base: [ValueVersionId(keepAlive.txId, 0)]), alsoParents: [keepAlive.txId]);
    expect(engine.apply(state, afterRestore).status, ApplyStatus.applied, reason: 'a delete causally after a keep-alive legitimately retires the restored block');
  });

  test('fractional order keys generate deterministically between neighbors', () {
    expect(FractionalOrderKeys.first(), 'n');
    final before = FractionalOrderKeys.before('n');
    final after = FractionalOrderKeys.after('n');
    expect(FractionalOrderKeys.compare(before, 'n'), lessThan(0));
    expect(FractionalOrderKeys.compare(after, 'n'), greaterThan(0));

    var keys = [FractionalOrderKeys.first(), FractionalOrderKeys.after('n')];
    for (var i = 0; i < 12; i++) {
      keys = [...keys]..sort(FractionalOrderKeys.compare);
      final inserted = i.isEven ? FractionalOrderKeys.between(keys.first, keys[1]) : FractionalOrderKeys.between(keys[keys.length - 2], keys.last);
      keys = i.isEven ? ([...keys]..insert(1, inserted)) : ([...keys]..insert(keys.length - 1, inserted));
      for (var j = 0; j + 1 < keys.length; j++) {
        expect(FractionalOrderKeys.compare(keys[j], keys[j + 1]), lessThan(0), reason: 'keys stay strictly ordered at step $i');
      }
    }
    expect(() => FractionalOrderKeys.between('b', 'a'), throwsFormatException);
    expect(() => FractionalOrderKeys.validate('Nope'), throwsFormatException);
  });
}
