// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Compact working state (openspec/reference/sync-transactions-v3.md §5): merge-state
// is the current state plus causal metadata, never a second history. These tests
// pin the storage model: only heads hold values, covered versions keep
// identity/base/policy metadata under an explicit evicted marker, and applied
// transactions are compact summaries (stream/seq/HLC/parents/change count/
// content hash) — the full transactions and their changes live in the
// verified journal. Classification, conflicts, resolutions, deletions, and
// cross-order convergence must be unaffected. This is a structural contract,
// not a performance test: the metadata DAG legitimately grows with history.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/merge_state_codec.dart';

import 'sync_v3_harness.dart';

void main() {
  late MergeEngine engine;

  setUp(() {
    engine = MergeEngine();
  });

  /// The structural contract of compact merge-state: value records exist
  /// only for heads, covered versions carry causal metadata only, placement
  /// is exempt (its tiny structural values back the display fallbacks), and
  /// no full transaction payload is retained.
  void assertCompactMergeState(MergeState state) {
    for (final block in state.blocks.values) {
      for (final (field, fieldState) in block.allVersionedFields) {
        // Every head holds a value record; with eviction enabled the value
        // records are exactly the heads; placement additionally retains its
        // tiny covered records for the display fallbacks.
        expect(fieldState.headKeys.every(fieldState.versions.containsKey), isTrue, reason: 'every head holds a value record ($field of ${block.blockId})');
        if (fieldState.evictCoveredValues) {
          expect(fieldState.versions.length, fieldState.headKeys.length, reason: 'only heads hold value records ($field of ${block.blockId})');
        } else {
          expect(fieldState.historical, isEmpty, reason: 'placement never evicts ($field of ${block.blockId})');
        }
      }
    }
    for (final summary in state.transactions.values) {
      expect(summary.txId.canonical, isNotEmpty);
      expect(summary.changeCount, greaterThan(0));
    }
  }

  String snapshotOf(MergeState state) => writeStrictJsonString(state.canonicalSnapshot());

  group('compact value storage', () {
    test('a long edit series keeps the value only at the current head; covered versions keep causal metadata', () {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final create = alice.build((c) {
        c.create('b1', 'paragraph', content: ChangeList.text('EVICT-ME-initial'));
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);

      final createContent = ValueVersionId(create.txId, 0);
      var base = createContent;
      final edits = <SyncTransaction>[];
      for (var i = 0; i < 8; i++) {
        final edit = alice.build((c) {
          c.field('b1', 'content', base: [base], value: ChangeList.text('edit-$i'));
        });
        expect(engine.apply(state, edit).status, ApplyStatus.applied);
        edits.add(edit);
        base = ValueVersionId(edit.txId, 0);
      }

      final content = state.block('b1').content;
      // The value is available only at the current head.
      expect(content.headKeys, [base.canonical]);
      expect(content.versions.keys, [base.canonical]);
      expect(content.versions[base.canonical]!.value, ChangeList.text('edit-7'));
      // Every older version is covered metadata: identity, base, policy —
      // the causal chain is intact without any payload.
      expect(content.historical.length, 8);
      expect(content.historical[createContent.canonical]!.base, isEmpty);
      var expectedBase = createContent;
      for (final edit in edits.take(edits.length - 1)) {
        final version = ValueVersionId(edit.txId, 0);
        expect(content.historical[version.canonical]!.base.map((b) => b.canonical), [expectedBase.canonical]);
        expectedBase = version;
      }
      // The head's base closes the chain.
      expect(content.versions[base.canonical]!.base.map((b) => b.canonical), [expectedBase.canonical]);
      // Applied transactions are summaries: causal position and HLC, no changes.
      expect(state.transactions.length, 9);
      for (final summary in state.transactions.values) {
        expect(summary.changeCount, 1);
      }
      // The snapshot reflects the compact model: an explicit evicted marker,
      // and a covered intermediate payload appears nowhere in merge-state
      // (the initial value survives only in the block's creation state).
      final snapshot = snapshotOf(state);
      expect(snapshot, isNot(contains('edit-3')));
      expect(snapshot, contains('edit-7'));
      expect(snapshot, contains('"evicted":true'));
      assertCompactMergeState(state);
    });

    test('a late edit on an evicted base classifies causally without the old value and without an unknown-base error', () {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
      final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003');
      final create = alice.build((c) {
        c.create('b1', 'paragraph', content: ChangeList.text('old-value-gone'));
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      final v1 = ValueVersionId(create.txId, 0);

      final edit = alice.build((c) {
        c.field('b1', 'content', base: [v1], value: ChangeList.text('current'));
      });
      expect(engine.apply(state, edit).status, ApplyStatus.applied);
      final v2 = ValueVersionId(edit.txId, 0);

      // Bob saw the current head: a fast-forward over the evicted chain —
      // classification reads only base/DAG metadata, never the old value.
      final forward = bob.build((c) {
        c.field('b1', 'content', base: [v2], value: ChangeList.text('forward'));
      }, alsoParents: [edit.txId]);
      expect(engine.apply(state, forward).status, ApplyStatus.applied);
      final v3 = ValueVersionId(forward.txId, 0);
      final content = state.block('b1').content;
      expect(content.headKeys, [v3.canonical]);
      expect(content.historical.containsKey(v1.canonical), isTrue);
      expect(content.historical.containsKey(v2.canonical), isTrue);

      // Carol built on v2 without seeing v3: v2 no longer covers the current
      // head, so by the §5 rules this is concurrent — still no pending, no
      // unknown-base error, and no read of any evicted value.
      final late = carol.build((c) {
        c.field('b1', 'content', base: [v2], value: ChangeList.text('late'));
      }, alsoParents: [edit.txId]);
      final result = engine.apply(state, late);
      expect(result.status, ApplyStatus.applied);
      expect(state.block('b1').content.headKeys, [v3.canonical, ValueVersionId(late.txId, 0).canonical]);
      assertCompactMergeState(state);
    });
  });

  group('conflicts and resolutions over evicted history', () {
    test('a conflict and its explicit resolution work after eviction; a new differing value reopens the conflict', () {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
      final create = alice.build((c) {
        c.create('b1', 'paragraph', content: ChangeList.text('base-gone'));
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      final v1 = ValueVersionId(create.txId, 0);

      final editA = alice.build((c) {
        c.field('b1', 'content', base: [v1], value: ChangeList.text('A'));
      });
      final editB = bob.build((c) {
        c.field('b1', 'content', base: [v1], value: ChangeList.text('B'));
      }, alsoParents: [create.txId]);
      expect(engine.apply(state, editA).status, ApplyStatus.applied);
      expect(engine.apply(state, editB).status, ApplyStatus.applied);
      final vA = ValueVersionId(editA.txId, 0);
      final vB = ValueVersionId(editB.txId, 0);
      final content = state.block('b1').content;
      expect(content.headKeys, [vA.canonical, vB.canonical]);
      expect(content.historical.containsKey(v1.canonical), isTrue);

      // Explicit resolution covering every competing version.
      final resolve = alice.build((c) {
        c.resolveField('b1', 'content', base: [vA, vB], value: ChangeList.text('resolved'));
      }, alsoParents: [editB.txId]);
      expect(engine.apply(state, resolve).status, ApplyStatus.applied);
      final vR = ValueVersionId(resolve.txId, 0);
      expect(state.block('b1').content.headKeys, [vR.canonical]);
      expect(state.fieldConflicts, isEmpty);

      // A new differing value concurrent with the resolution reopens the
      // conflict against the resolution head.
      final editC = bob.build((c) {
        c.field('b1', 'content', base: [vB], value: ChangeList.text('C-again'));
      }, alsoParents: [resolve.txId]);
      expect(engine.apply(state, editC).status, ApplyStatus.applied);
      final conflicts = state.fieldConflicts.where((c) => c.field == 'content').toList();
      expect(conflicts, hasLength(1));
      expect(conflicts.single.versions.map((v) => v.version.canonical), [vR.canonical, ValueVersionId(editC.txId, 0).canonical]);
      // Readers still see the competing values (heads are never evicted).
      expect(conflicts.single.versions.map((v) => v.value), [ChangeList.text('resolved'), ChangeList.text('C-again')]);
      assertCompactMergeState(state);
    });
  });

  group('convergence of the compact model', () {
    test('two replay orders produce the identical compact canonical snapshot', () {
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');

      // One causal history: creation, a linear chain, a concurrent pair and
      // its explicit resolution — every covered payload must be evicted in
      // both replay orders.
      final create = alice.build((c) {
        c.create('page1', 'page');
        c.create('b1', 'paragraph', parent: 'page1', order: 'a', content: ChangeList.text('v0'));
        c.create('b2', 'paragraph', parent: 'page1', order: 'b', content: ChangeList.text('w0'));
      });
      final v1 = ValueVersionId(create.txId, 1);
      final e1 = alice.build((c) {
        c.field('b1', 'content', base: [v1], value: ChangeList.text('v1'));
      });
      final vE1 = ValueVersionId(e1.txId, 0);
      final e2 = alice.build((c) {
        c.field('b1', 'content', base: [vE1], value: ChangeList.text('v2'));
        c.field('b2', 'content', base: [ValueVersionId(create.txId, 2)], value: ChangeList.text('w1'));
      });
      final vE2 = ValueVersionId(e2.txId, 0);
      final remote = bob.build((c) {
        c.field('b1', 'content', base: [vE1], value: ChangeList.text('remote'));
      }, alsoParents: [e1.txId]);
      final vRemote = ValueVersionId(remote.txId, 0);
      final resolve = bob.build((c) {
        c.resolveField('b1', 'content', base: [vE2, vRemote], value: ChangeList.text('settled'));
      }, alsoParents: [e2.txId]);

      final txs = [create, e1, e2, remote, resolve];

      String run(List<SyncTransaction> order) {
        final state = MergeState();
        // Pending-on-missing-parents retry loop, like the rebuilder's apply
        // pass: a transaction held whole retries after its parents land.
        var remaining = order;
        while (remaining.isNotEmpty) {
          final deferred = <SyncTransaction>[];
          var progressed = false;
          for (final tx in remaining) {
            final result = engine.apply(state, tx);
            expect(result.status, isNot(ApplyStatus.rejected), reason: '${tx.txId.canonical}: ${result.reason}');
            if (result.status == ApplyStatus.pending) {
              deferred.add(tx);
            } else {
              progressed = true;
            }
          }
          remaining = deferred;
          if (!progressed) break;
        }
        expect(remaining, isEmpty, reason: 'every transaction merges once causality is complete');
        assertCompactMergeState(state);
        return snapshotOf(state);
      }

      final forward = run([...txs]..sort((a, b) => a.txId.compareTo(b.txId)));
      final backward = run([...txs]..sort((a, b) => b.txId.compareTo(a.txId)));
      expect(forward, backward);
      // The compact snapshot carries the evicted marker and none of the
      // covered payloads.
      expect(forward, contains('"evicted":true'));
      expect(forward, isNot(contains('v1')));
      expect(forward, isNot(contains('remote')));
      expect(forward, contains('settled'));
    });

    test('deletions keep their tombstones and outcomes over evicted value history', () {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
      final create = alice.build((c) {
        c.create('page1', 'page');
        c.create('b1', 'paragraph', parent: 'page1', order: 'a', content: ChangeList.text('d0'));
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      final placement = ValueVersionId(create.txId, 1);

      // Bob's content edit is concurrent with the deletion: it is work the
      // deleter never saw, so the retirement is contested (§7).
      final edit = bob.build((c) {
        c.field('b1', 'content', base: [placement], value: ChangeList.text('d1'));
      }, alsoParents: [create.txId]);
      expect(engine.apply(state, edit).status, ApplyStatus.applied);
      final vEdit = ValueVersionId(edit.txId, 0);

      final delete = alice.build((c) {
        c.delete('b1', base: [placement]);
      }, alsoParents: [create.txId]);
      expect(engine.apply(state, delete).status, ApplyStatus.applied);
      expect(state.block('b1').retired, isTrue);
      expect(state.block('b1').tombstone!.deleteVersions, [ValueVersionId(delete.txId, 0)]);
      expect(state.deriveStructuralConflicts().where((c) => c.blockId == 'b1'), isNotEmpty);

      // Keep-alive covering the derived delete/modify conflict: the
      // resolution base identifies the delete version and the competing
      // content version (§7). The tombstone stays permanent with the
      // resolution base merged in; the placement fast-forwards.
      final keepAlive = alice.build((c) {
        c.resolveStructure('b1', parent: 'page1', order: 'a', base: [ValueVersionId(delete.txId, 0), vEdit]);
      }, alsoParents: [edit.txId]);
      final keepAliveResult = engine.apply(state, keepAlive);
      expect(keepAliveResult.status, ApplyStatus.applied, reason: keepAliveResult.reason);
      final block = state.block('b1');
      expect(block.retired, isFalse);
      expect(block.tombstone, isNotNull);
      expect(block.tombstone!.base.map((b) => b.canonical), contains(ValueVersionId(delete.txId, 0).canonical));
      expect(block.tombstone!.base.map((b) => b.canonical), contains(vEdit.canonical));
      // The current content survives; the covered chain stays metadata.
      expect(block.content.versions[ValueVersionId(edit.txId, 0).canonical]!.value, ChangeList.text('d1'));
      expect(block.content.historical.containsKey(placement.canonical), isTrue);
      assertCompactMergeState(state);
    });
  });

  group('stream head index and placement edge cache', () {
    test('appliedStreamHead tracks a long save sequence O(1) and the seq rules are unchanged', () {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');

      final create = alice.build((c) {
        c.create('page-1', 'page', props: {'title': 'p'});
        c.create('b1', 'paragraph', parent: 'page-1', content: ChangeList.text('v1'));
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      var base = ValueVersionId(create.txId, 1);
      for (var seq = 2; seq <= 300; seq++) {
        final edit = alice.build((c) => c.field('b1', 'content', base: [base], value: ChangeList.text('v$seq')));
        expect(engine.apply(state, edit).status, ApplyStatus.applied);
        base = ValueVersionId(edit.txId, 0);
      }
      expect(state.transactions, hasLength(300));
      expect(state.appliedStreamHead(alice.streamId.canonical), 300);
      expect(state.appliedStreamHead(bob.streamId.canonical), 0, reason: 'an untouched stream costs nothing');

      // An independent stream starts at seq 1 next to a 300-deep history.
      final bobFirst = bob.build((c) => c.create('b2', 'paragraph', parent: 'page-1', content: ChangeList.text('bob')));
      expect(engine.apply(state, bobFirst).status, ApplyStatus.applied);
      expect(state.appliedStreamHead(bob.streamId.canonical), 1);

      // Gap: seq 302 without the seq-301 predecessor is pending, not applied.
      final gapTx = SyncTransaction(
        streamId: alice.streamId,
        seq: 302,
        hlcKey: '1-0-node',
        parents: [TransactionId(alice.streamId, 301)],
        changes: [
          FieldValueChange(
            blockId: 'b1',
            field: 'content',
            base: [base],
            version: ValueVersionId(TransactionId(alice.streamId, 302), 0),
            value: ChangeList.text('gap'),
            policy: 'conflict',
          ),
        ],
      );
      expect(engine.apply(state, gapTx).status, ApplyStatus.pending);

      // The own predecessor MUST be referenced.
      final noParentTx = SyncTransaction(
        streamId: alice.streamId,
        seq: 301,
        hlcKey: '1-0-node',
        parents: const [],
        changes: [
          FieldValueChange(
            blockId: 'b1',
            field: 'content',
            base: [base],
            version: ValueVersionId(TransactionId(alice.streamId, 301), 0),
            value: ChangeList.text('no-parent'),
            policy: 'conflict',
          ),
        ],
      );
      expect(engine.apply(state, noParentTx).status, ApplyStatus.rejected);

      // Same ID, different content is still a fork rejection.
      final forkTx = SyncTransaction(
        streamId: alice.streamId,
        seq: 150,
        hlcKey: '1-0-node',
        parents: [TransactionId(alice.streamId, 149)],
        changes: [
          FieldValueChange(
            blockId: 'b1',
            field: 'content',
            base: const [],
            version: ValueVersionId(TransactionId(alice.streamId, 150), 0),
            value: ChangeList.text('fork'),
            policy: 'conflict',
          ),
        ],
      );
      expect(engine.apply(state, forkTx).status, ApplyStatus.rejected);

      // The codec restore rebuilds the head index: a warm-restarted state
      // accepts the next sequence immediately.
      const codec = MergeStateCodec();
      final restored = codec.decodeRows(codec.encodeRows(state));
      expect(restored.appliedStreamHead(alice.streamId.canonical), 300);
      // Only the required predecessor is hydrated from the journal, not all history.
      restored.recordAppliedTransaction(state.transactions[TransactionId(alice.streamId, 300).canonical]!);
      final next = alice.build((c) => c.field('b1', 'content', base: [base], value: ChangeList.text('v301')));
      expect(engine.apply(restored, next).status, ApplyStatus.applied);
      expect(restored.appliedStreamHead(alice.streamId.canonical), 301);
    });

    test('content-only saves reuse the placement edge index; structural changes invalidate exactly once', () {
      final state = MergeState();
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final create = alice.build((c) {
        c.create('page-1', 'page', props: {'title': 'p'});
        c.create('a', 'paragraph', parent: 'page-1', order: 'a', content: ChangeList.text('a'));
        c.create('b', 'paragraph', parent: 'page-1', order: 'b', content: ChangeList.text('b'));
        c.create('c', 'paragraph', parent: 'page-1', order: 'c', content: ChangeList.text('c'));
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      state.deriveStructuralConflicts(); // warm the cache
      final baseline = state.debugPlacementEdgeRebuildCount;

      // 200 content-only saves, each followed by a notifier-style derivation:
      // the edge index must NOT be rebuilt — no placement fact changed.
      var base = ValueVersionId(create.txId, 1);
      for (var seq = 0; seq < 200; seq++) {
        final edit = alice.build((c) => c.field('a', 'content', base: [base], value: ChangeList.text('edit-$seq')));
        expect(engine.apply(state, edit).status, ApplyStatus.applied);
        base = ValueVersionId(edit.txId, 0);
        expect(state.deriveStructuralConflicts(), isEmpty);
      }
      expect(state.debugPlacementEdgeRebuildCount, baseline, reason: 'content-only applies never rebuild the placement edge index');

      // One cross-page move invalidates it exactly on the next derivation,
      // and the displayed parent answers from the live field states.
      final move = alice.build((c) => c.placement('b', parent: 'a', order: 'n', base: [ValueVersionId(create.txId, 2)]));
      expect(engine.apply(state, move).status, ApplyStatus.applied);
      expect(state.debugPlacementEdgeRebuildCount, baseline + 1, reason: 'the structural apply rebuilt the index once');
      expect(state.displayedParent('b'), 'a');
      expect(state.deriveStructuralConflicts(), isEmpty);
      expect(state.debugPlacementEdgeRebuildCount, baseline + 1, reason: 'the rebuilt index is cached again');

      // A deletion is edge-relevant too: retirement changes the tree.
      final delete = alice.build((c) => c.delete('c', base: [ValueVersionId(create.txId, 3)]), alsoParents: [move.txId]);
      expect(engine.apply(state, delete).status, ApplyStatus.applied);
      expect(state.debugPlacementEdgeRebuildCount, baseline + 2, reason: 'the delete invalidated the index exactly once more');
      expect(state.blocks['c']!.retired, isTrue);
      expect(state.deriveStructuralConflicts(), isEmpty);
    });
  });

  group('deep ancestry walks', () {
    const deepChain = 100000;
    final stream = StreamId('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    ValueVersionId versionAt(int seq) => ValueVersionId(TransactionId(stream, seq), 0);

    test('a $deepChain-deep covered version chain answers ancestry without overflowing the stack', () {
      final fieldState = FieldMergeState();
      ValueVersionId? previous;
      for (var seq = 1; seq <= deepChain; seq++) {
        final version = versionAt(seq);
        fieldState.applyFastForward(FieldVersionRecord(version: version, value: 'v$seq', base: [if (previous != null) previous], policy: FieldMergePolicy.conflict));
        previous = version;
      }
      // Exactly one head value record; every covered version is metadata.
      expect(fieldState.versions.length, 1);
      expect(fieldState.historical.length, deepChain - 1);
      expect(fieldState.isAncestorVersion(versionAt(1), versionAt(deepChain)), isTrue);
      expect(fieldState.isAncestorVersion(versionAt(deepChain), versionAt(1)), isFalse);
    });

    test('a $deepChain-deep transaction parent chain answers ancestry without overflowing the stack', () {
      final state = MergeState();
      TransactionId? previous;
      for (var seq = 1; seq <= deepChain; seq++) {
        final txId = TransactionId(stream, seq);
        state.transactions[txId.canonical] = AppliedTransactionSummary(
          streamId: stream,
          seq: seq,
          txId: txId,
          hlcKey: '1-0-node',
          parents: [if (previous != null) previous],
          changeCount: 1,
          contentHash: 'hash-$seq',
        );
        previous = txId;
      }
      expect(state.isAncestorTransaction(TransactionId(stream, 1), TransactionId(stream, deepChain)), isTrue);
      expect(state.isAncestorTransaction(TransactionId(stream, deepChain), TransactionId(stream, 1)), isFalse);
    });

    test('a corrupted base cycle in the metadata DAG terminates instead of hanging', () {
      final fieldState = FieldMergeState();
      final v1 = versionAt(1);
      final v2 = versionAt(2);
      final v3 = versionAt(3);
      final v4 = versionAt(4);
      fieldState.historical[v1.canonical] = HistoricalVersionRecord(version: v1, base: [v2], policy: FieldMergePolicy.conflict);
      fieldState.historical[v2.canonical] = HistoricalVersionRecord(version: v2, base: [v3], policy: FieldMergePolicy.conflict);
      fieldState.historical[v3.canonical] = HistoricalVersionRecord(version: v3, base: [v1], policy: FieldMergePolicy.conflict);
      // Not reachable from the cycle: the walk exhausts the corrupted
      // component and returns false instead of looping forever.
      expect(fieldState.isAncestorVersion(v4, v1), isFalse);
    });

    test('a corrupted parent cycle in the transaction DAG terminates instead of hanging', () {
      final state = MergeState();
      const n = 4;
      for (var seq = 1; seq <= n; seq++) {
        final txId = TransactionId(stream, seq);
        final parent = TransactionId(stream, seq == n ? 1 : seq + 1);
        state.transactions[txId.canonical] = AppliedTransactionSummary(
          streamId: stream,
          seq: seq,
          txId: txId,
          hlcKey: '1-0-node',
          parents: [parent],
          changeCount: 1,
          contentHash: 'hash-$seq',
        );
      }
      expect(state.isAncestorTransaction(TransactionId(stream, n + 1), TransactionId(stream, 1)), isFalse);
    });
  });
}
