// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Explicit conflict resolution and exact-value equivalence
// (docs/contracts/sync-transactions-v3.md §5.1,
// 02-page-editing-and-saving.spec "Saved conflicts"): only an explicit
// resolveField resolves a conflict and its base MUST cover every resolved
// version; an exactly equal concurrent value becomes equivalent without a
// new visible conflict and behaves identically for later edits; a different
// concurrent value forms a new conflict requiring a new explicit resolution.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

import 'sync_v3_harness.dart';

void main() {
  late SyncV3MergeEngine engine;

  setUp(() {
    engine = SyncV3MergeEngine();
  });

  ({MergeState state, ValueVersionId created, TxFactory alice, TxFactory bob}) setupBlock() {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('b1', 'paragraph', content: ChangeList.text('base'));
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    return (state: state, created: ValueVersionId(create.txId, 0), alice: alice, bob: TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002'));
  }

  List<ValueVersionId> headsOf(MergeState state) => [for (final key in state.block('b1').content.headKeys) ValueVersionId.parse(key)];

  test('concurrent content conflict, explicit resolution covering both versions', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('version A'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('version B'));
    }, alsoParents: [editA.txId]);
    engine.apply(fixture.state, editA);
    engine.apply(fixture.state, editB);
    expect(headsOf(fixture.state), hasLength(2));

    final aVersion = ValueVersionId(editA.txId, 0);
    final bVersion = ValueVersionId(editB.txId, 0);
    final resolution = fixture.alice.build((c) {
      c.resolveField('b1', 'content', base: [aVersion, bVersion], value: ChangeList.text('merged'));
    }, alsoParents: [editB.txId]);
    expect(engine.apply(fixture.state, resolution).status, ApplyStatus.applied);
    expect(headsOf(fixture.state), [ValueVersionId(resolution.txId, 0)]);
    expect(fixture.state.fieldConflicts, isEmpty);
  });

  test('a resolution that does not cover every competing version is rejected', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('version A'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('version B'));
    }, alsoParents: [editA.txId]);
    engine.apply(fixture.state, editA);
    engine.apply(fixture.state, editB);

    final incomplete = fixture.alice.build((c) {
      c.resolveField('b1', 'content', base: [ValueVersionId(editA.txId, 0)], value: ChangeList.text('merged'));
    }, alsoParents: [editB.txId]);
    final result = engine.apply(fixture.state, incomplete);
    expect(result.status, ApplyStatus.rejected);
    expect(headsOf(fixture.state), hasLength(2));
  });

  test('exact-value equivalence: an equal concurrent value adds no visible conflict and stays equivalent for descendants', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('same text'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('same text'));
    }, alsoParents: [editA.txId]);
    engine.apply(fixture.state, editA);
    engine.apply(fixture.state, editB);

    // Equal concurrent values: one visible head, equivalence recorded.
    expect(headsOf(fixture.state), hasLength(1));
    final family = fixture.state.block('b1').content;
    expect(family.equivalence.equivalent(ValueVersionId(editA.txId, 0).canonical, ValueVersionId(editB.txId, 0).canonical), isTrue);
    expect(fixture.state.fieldConflicts, isEmpty);

    // A descendant based on either equivalent version classifies identically:
    // both fast-forward over the shared equivalent head.
    final descendant = fixture.bob.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(editB.txId, 0)], value: ChangeList.text('descendant'));
    }, alsoParents: [editA.txId]);
    expect(engine.apply(fixture.state, descendant).status, ApplyStatus.applied);
    expect(headsOf(fixture.state), [ValueVersionId(descendant.txId, 0)]);
  });

  test('equivalence between a resolution and a late equal concurrent version is retained', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('B'));
    }, alsoParents: [editA.txId]);
    engine.apply(fixture.state, editA);
    engine.apply(fixture.state, editB);

    final aVersion = ValueVersionId(editA.txId, 0);
    final bVersion = ValueVersionId(editB.txId, 0);
    final resolution = fixture.alice.build((c) {
      c.resolveField('b1', 'content', base: [aVersion, bVersion], value: ChangeList.text('merged'));
    }, alsoParents: [editB.txId]);
    engine.apply(fixture.state, resolution);

    // A third device concurrently produced exactly the resolution value.
    final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003');
    final lateSame = carol.build((c) {
      c.field('b1', 'content', base: [bVersion], value: ChangeList.text('merged'));
    }, alsoParents: [editB.txId]);
    expect(engine.apply(fixture.state, lateSame).status, ApplyStatus.applied);

    expect(headsOf(fixture.state), hasLength(1));
    expect(fixture.state.fieldConflicts, isEmpty);
    final family = fixture.state.block('b1').content;
    expect(family.equivalence.equivalent(ValueVersionId(resolution.txId, 0).canonical, ValueVersionId(lateSame.txId, 0).canonical), isTrue);

    // A later edit based on the late equivalent version fast-forwards, exactly
    // as an edit based on the resolution itself would.
    final descendant = carol.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(lateSame.txId, 0)], value: ChangeList.text('next'));
    });
    expect(engine.apply(fixture.state, descendant).status, ApplyStatus.applied);
    expect(headsOf(fixture.state), [ValueVersionId(descendant.txId, 0)]);
  });

  test('a different concurrent value after a resolution forms a new conflict requiring a new explicit resolution', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('B'));
    }, alsoParents: [editA.txId]);
    engine.apply(fixture.state, editA);
    engine.apply(fixture.state, editB);

    final aVersion = ValueVersionId(editA.txId, 0);
    final bVersion = ValueVersionId(editB.txId, 0);
    final resolution = fixture.alice.build((c) {
      c.resolveField('b1', 'content', base: [aVersion, bVersion], value: ChangeList.text('merged'));
    }, alsoParents: [editB.txId]);
    engine.apply(fixture.state, resolution);
    final resolutionVersion = ValueVersionId(resolution.txId, 0);

    // Carol's concurrent value differs from the resolution: new conflict.
    final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003');
    final different = carol.build((c) {
      c.field('b1', 'content', base: [bVersion], value: ChangeList.text('different'));
    }, alsoParents: [editB.txId]);
    expect(engine.apply(fixture.state, different).status, ApplyStatus.applied);
    expect(headsOf(fixture.state), hasLength(2));
    expect(fixture.state.fieldConflicts, hasLength(1));

    // The first resolution cannot resolve the new conflict: its base does not
    // cover the new competing version. A different stream is used so the
    // rejected transaction does not break Alice's sequence continuity.
    final staleResolution = TxFactory('dddddddd-0000-4000-8000-000000000009', '00000000-1111-4000-8000-000000000009').build((c) {
      c.resolveField('b1', 'content', base: [aVersion, bVersion], value: ChangeList.text('merged again'));
    }, alsoParents: [editA.txId, editB.txId]);
    expect(engine.apply(fixture.state, staleResolution).status, ApplyStatus.rejected);

    // A new resolution covering every competing version applies.
    final newVersion = ValueVersionId(different.txId, 0);
    final freshResolution = fixture.alice.build((c) {
      c.resolveField('b1', 'content', base: [resolutionVersion, newVersion], value: ChangeList.text('final'));
    }, alsoParents: [different.txId]);
    expect(engine.apply(fixture.state, freshResolution).status, ApplyStatus.applied);
    expect(headsOf(fixture.state), [ValueVersionId(freshResolution.txId, 0)]);
    expect(fixture.state.fieldConflicts, isEmpty);
  });

  test('the same scenario converges regardless of delivery order', () {
    List<String> scenario(bool bobFirst) {
      final fixture = setupBlock();
      final editA = fixture.alice.build((c) {
        c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
      });
      final editB = fixture.bob.build((c) {
        c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('B'));
      }, alsoParents: [fixture.created.transactionId]);
      final resolution = fixture.alice.build((c) {
        c.resolveField('b1', 'content', base: [ValueVersionId(editA.txId, 0), ValueVersionId(editB.txId, 0)], value: ChangeList.text('merged'));
      }, alsoParents: [editB.txId]);
      final late = fixture.bob.build((c) {
        c.field('b1', 'content', base: [ValueVersionId(editB.txId, 0)], value: ChangeList.text('merged'));
      }, alsoParents: [resolution.txId]);
      final txs = bobFirst ? [editB, editA, resolution, late] : [editA, editB, resolution, late];
      for (final tx in txs) {
        final result = engine.apply(fixture.state, tx);
        expect(result.merged, isTrue, reason: tx.txId.canonical);
      }
      return [for (final version in headsOf(fixture.state)) version.canonical];
    }

    expect(scenario(true), scenario(false));
  });
}
