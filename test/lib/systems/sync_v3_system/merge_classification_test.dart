// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Causal classification of state-based field values
// (docs/contracts/sync-transactions-v3.md §5): fast-forward, already covered,
// and concurrent are decided by base/history reachability, never by HLC; a
// missing or unknown base is never treated as fast-forward; only an explicit
// resolveField change resolves a conflict; a rejected transaction never
// mutates merge-state.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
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
      c.create('page1', 'page');
      c.create('b1', 'paragraph', parent: 'page1', content: ChangeList.text('base'));
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    return (state: state, created: ValueVersionId(create.txId, 1), alice: alice, bob: TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002'));
  }

  test('fast-forward: incoming base covers the current head', () {
    final fixture = setupBlock();
    final tx = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('edited'));
    });
    final result = engine.apply(fixture.state, tx);
    expect(result.status, ApplyStatus.applied);
    expect(fixture.state.block('b1').content.headKeys, [ValueVersionId(tx.txId, 0).canonical]);
  });

  test('already covered: re-applying the same transaction is idempotent', () {
    final fixture = setupBlock();
    final tx = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('edited'));
    });
    expect(engine.apply(fixture.state, tx).status, ApplyStatus.applied);
    final again = engine.apply(fixture.state, tx);
    expect(again.status, ApplyStatus.alreadyApplied);
    expect(fixture.state.block('b1').content.headKeys, [ValueVersionId(tx.txId, 0).canonical]);
  });

  test('concurrent: base not covering the current head applies the conflict policy', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('B'));
    }, alsoParents: [editA.txId]);
    expect(engine.apply(fixture.state, editA).status, ApplyStatus.applied);
    expect(engine.apply(fixture.state, editB).status, ApplyStatus.applied);

    final content = fixture.state.block('b1').content;
    expect(content.headKeys, hasLength(2));
    final conflicts = fixture.state.fieldConflicts.where((c) => c.field == 'content').toList();
    expect(conflicts, hasLength(1));
    expect(conflicts.single.versions, hasLength(2));
    expect(conflicts.single.base.map((b) => b.canonical), [fixture.created.canonical]);
  });

  test('unknown base is never a fast-forward: the transaction stays pending whole', () {
    final fixture = setupBlock();
    final stranger = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003');
    final tx = stranger.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(TransactionId(stranger.streamId, 99), 0)], value: ChangeList.text('x'));
    }, alsoParents: [fixture.alice.currentId]);
    final result = engine.apply(fixture.state, tx);
    expect(result.status, ApplyStatus.pending);
    // Nothing was applied: no new version, no transaction record.
    expect(fixture.state.transactions.length, 1);
    expect(fixture.state.block('b1').content.versions, hasLength(1));
  });

  test('HLC does not establish causality: a far-future HLC with a stale base is concurrent', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
    });
    expect(engine.apply(fixture.state, editA).status, ApplyStatus.applied);

    // Carol's clock is far ahead, but her base is the creation version: the
    // current head (Alice's edit) is not covered, so this is concurrent.
    final carol = TxFactory('cccccccc-0000-4000-8000-000000000003', '00000000-1111-4000-8000-000000000003');
    final editC = carol.build(
      (c) {
        c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('C'));
      },
      alsoParents: [editA.txId],
      hlcMs: 999999999999,
    );
    expect(engine.apply(fixture.state, editC).status, ApplyStatus.applied);
    final content = fixture.state.block('b1').content;
    expect(content.headKeys, hasLength(2));
    expect(content.headKeys, contains(ValueVersionId(editA.txId, 0).canonical));
    expect(content.headKeys, contains(ValueVersionId(editC.txId, 0).canonical));
  });

  test('missing own-stream predecessor leaves the transaction pending whole', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
    });
    final editB = fixture.alice.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(editA.txId, 0)], value: ChangeList.text('B'));
    });

    // seq 3 arrives before seq 2: held whole, never partially applied.
    expect(engine.apply(fixture.state, editB).status, ApplyStatus.pending);
    expect(fixture.state.transactions.length, 1);
    expect(fixture.state.block('b1').content.headKeys, [fixture.created.canonical]);

    // After the predecessor lands, the held transaction applies cleanly.
    expect(engine.apply(fixture.state, editA).status, ApplyStatus.applied);
    expect(engine.apply(fixture.state, editB).status, ApplyStatus.applied);
    expect(fixture.state.block('b1').content.headKeys, [ValueVersionId(editB.txId, 0).canonical]);
  });

  test('an ordinary field change whose base covers a conflict is rejected: only explicit resolveField resolves', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('B'));
    }, alsoParents: [editA.txId]);
    engine.apply(fixture.state, editA);
    engine.apply(fixture.state, editB);

    // The writer saw both competing versions, but this is an ordinary save,
    // not a user resolution (§5.1).
    final plain = fixture.bob.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(editA.txId, 0), ValueVersionId(editB.txId, 0)], value: ChangeList.text('not a resolution'));
    }, alsoParents: [editA.txId]);
    final result = engine.apply(fixture.state, plain);
    expect(result.status, ApplyStatus.rejected);
    // Rejection is atomic: the conflict is unchanged.
    expect(fixture.state.block('b1').content.headKeys, hasLength(2));
    expect(fixture.state.fieldConflicts, hasLength(1));
  });

  test('independent fields of the same block merge without a whole-block winner', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A content'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'props.status', base: const [], value: 'doing');
    }, alsoParents: [editA.txId]);
    expect(engine.apply(fixture.state, editA).status, ApplyStatus.applied);
    expect(engine.apply(fixture.state, editB).status, ApplyStatus.applied);

    final block = fixture.state.block('b1');
    expect(block.content.headKeys, [ValueVersionId(editA.txId, 0).canonical]);
    expect(block.prop('status').headKeys, [ValueVersionId(editB.txId, 0).canonical]);
    expect(fixture.state.fieldConflicts, isEmpty);
  });

  test('LWW policy selects deterministically by the total order, independent of delivery order', () {
    MergeState buildState({required bool bobFirst}) {
      final state = MergeState(
        schemas: BlockSchemaRegistry(
          properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.lww)],
        ),
      );
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001', clockBase: 1000000);
      final create = alice.build((c) {
        c.create('b1', 'task', props: {'status': 'todo'});
      });
      expect(engine.apply(state, create).status, ApplyStatus.applied);
      final created = ValueVersionId(create.txId, 0);

      final editA = alice.build((c) {
        c.field('b1', 'props.status', base: [created], value: 'doing', policy: 'lww');
      });
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002', clockBase: 2000000);
      final editB = bob.build((c) {
        c.field('b1', 'props.status', base: [created], value: 'done', policy: 'lww');
      }, alsoParents: [create.txId]);
      engine.apply(state, bobFirst ? editB : editA);
      engine.apply(state, bobFirst ? editA : editB);
      return state;
    }

    final first = buildState(bobFirst: false);
    final second = buildState(bobFirst: true);
    // Bob's edit has the higher HLC and wins on both readers regardless of
    // delivery order.
    expect(first.block('b1').prop('status').headKeys, second.block('b1').prop('status').headKeys);
    expect(first.block('b1').prop('status').versions[first.block('b1').prop('status').headKeys.single]!.value, 'done');
    expect(first.fieldConflicts, isEmpty);
    expect(second.fieldConflicts, isEmpty);
  });

  test('a declared policy that mismatches the schema is unsupported, not applied', () {
    final fixture = setupBlock();
    final tx = fixture.alice.build((c) {
      c.field('b1', 'props.status', base: const [], value: 'doing', policy: 'lww');
    });
    final result = engine.apply(fixture.state, tx);
    expect(result.status, ApplyStatus.unsupported);
    expect(fixture.state.block('b1').props, isEmpty);
    expect(fixture.state.transactions.length, 1);
  });

  test('a type change without a registered conversion mapping is unsupported', () {
    final fixture = setupBlock();
    final tx = fixture.alice.build((c) {
      c.field('b1', 'type', base: [fixture.created], value: 'task');
    });
    final result = engine.apply(fixture.state, tx);
    expect(result.status, ApplyStatus.unsupported);
    expect(fixture.state.block('b1').type.headKeys, [fixture.created.canonical]);
  });

  test('a type change with a registered conversion mapping applies', () {
    final state = MergeState(
      schemas: BlockSchemaRegistry()..registerConversion(const TypeConversionMapping(from: 'paragraph', to: 'task')),
    );
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('b1', 'paragraph');
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    final tx = alice.build((c) {
      c.field('b1', 'type', base: [ValueVersionId(create.txId, 0)], value: 'task');
    });
    expect(engine.apply(state, tx).status, ApplyStatus.applied);
    expect(state.block('b1').type.versions[ValueVersionId(tx.txId, 0).canonical]!.value, 'task');
  });

  test('the snapshot schema set carries full semantics: different rules never hash alike', () {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('b1', 'task', props: {'status': 'todo'});
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    final reference = writeStrictJsonString(state.canonicalSnapshot());

    // Identical schema sets give identical schema sections.
    final same = MergeState(
      schemas: BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.conflict, schemaVersion: 2, reference: true)],
      ),
    );
    final other = MergeState(
      schemas: BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.conflict, schemaVersion: 2, reference: true)],
      ),
    );
    for (final target in [same, other]) {
      expect(engine.apply(target, create).status, ApplyStatus.applied);
    }
    final sameSnapshot = writeStrictJsonString(same.canonicalSnapshot());
    String schemasOf(String s) => s.substring(s.indexOf('"schemas"'), s.indexOf('"structuralConflicts"'));
    expect(schemasOf(sameSnapshot), schemasOf(writeStrictJsonString(other.canonicalSnapshot())));

    // Different policy, reference flag, version, or conversion semantics
    // change the state hash even when the visible values are identical.
    final variants = [
      BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.lww, schemaVersion: 2, reference: true)],
      ),
      BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.conflict, schemaVersion: 2)],
      ),
      BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.conflict, schemaVersion: 3, reference: true)],
      ),
    ];
    for (final schemas in variants) {
      final variant = MergeState(schemas: schemas);
      expect(engine.apply(variant, create).status, ApplyStatus.applied);
      final snapshot = writeStrictJsonString(variant.canonicalSnapshot());
      expect(snapshot, isNot(reference), reason: 'schema semantics must be part of the state hash');
      expect(schemasOf(snapshot), isNot(schemasOf(sameSnapshot)));
    }

    // Conversion semantics are named and fully defined; the snapshot carries
    // the semantics version (§4).
    final withConversion = MergeState(
      schemas: BlockSchemaRegistry()..registerConversion(const TypeConversionMapping(from: 'paragraph', to: 'task', mappingVersion: 4)),
    );
    expect(engine.apply(withConversion, create).status, ApplyStatus.applied);
    final conversionSnapshot = writeStrictJsonString(withConversion.canonicalSnapshot());
    expect(conversionSnapshot, isNot(reference));
    expect(schemasOf(conversionSnapshot), contains('"semantics":"preserve"'));
  });

  test('untouched blocks keep their identity across successful and rejected transactions', () {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('page1', 'page');
      c.create('b1', 'paragraph', parent: 'page1', order: 'a');
      c.create('other', 'paragraph', parent: 'page1', order: 'b');
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    final otherBlock = state.block('other');
    final otherVersions = otherBlock.content.versions;

    // A transaction touching only b1: the neighbor block is not cloned,
    // rewritten, or otherwise mutated.
    final edit = alice.build((c) {
      c.field('b1', 'props.status', base: const [], value: 'doing');
    });
    expect(engine.apply(state, edit).status, ApplyStatus.applied);
    expect(identical(state.block('other'), otherBlock), isTrue, reason: 'copy-on-write must not touch unaffected blocks');
    expect(identical(state.block('other').content.versions, otherVersions), isTrue);

    // A rejected transaction leaves affected and neighboring blocks as-is.
    final editA = alice.build((c) {
      c.field('b1', 'content', base: const [], value: ChangeList.text('A'));
    });
    final editB = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002').build((c) {
      c.field('b1', 'content', base: const [], value: ChangeList.text('B'));
    }, alsoParents: [create.txId]);
    engine.apply(state, editA);
    engine.apply(state, editB);
    final b1Block = state.block('b1');
    final rejected = alice.build((c) {
      c.field('b1', 'content', base: [ValueVersionId(editA.txId, 0), ValueVersionId(editB.txId, 0)], value: ChangeList.text('implicit resolution'));
    }, alsoParents: [editB.txId]);
    expect(engine.apply(state, rejected).status, ApplyStatus.rejected);
    expect(identical(state.block('b1'), b1Block), isTrue);
    expect(identical(state.block('other'), otherBlock), isTrue);
  });

  test('a transaction with empty changes requires an explicit protocol marker', () {
    final fixture = setupBlock();
    final empty = fixture.alice.build((c) {});
    expect(engine.apply(fixture.state, empty).status, ApplyStatus.rejected);
    expect(fixture.state.transactions.length, 1);

    final marker = SyncTransaction(
      streamId: fixture.alice.streamId,
      seq: empty.seq,
      hlcKey: '2000-0000-a1b2c3d4',
      parents: [TransactionId(fixture.alice.streamId, 1)],
      extension: const {'protocolMarker': 'noetec.epoch'},
    );
    expect(engine.apply(fixture.state, marker).status, ApplyStatus.applied);
  });

  test('a rejected transaction never partially mutates merge-state', () {
    final fixture = setupBlock();
    final editA = fixture.alice.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('A'));
    });
    final editB = fixture.bob.build((c) {
      c.field('b1', 'content', base: [fixture.created], value: ChangeList.text('B'));
    }, alsoParents: [editA.txId]);
    engine.apply(fixture.state, editA);
    engine.apply(fixture.state, editB);

    final before = writeStrictJsonString(fixture.state.canonicalSnapshot());
    // First change is valid, second is an implicit resolution: the whole
    // transaction must be rejected with no mutation.
    final tx = fixture.alice.build((c) {
      c.field('b1', 'props.status', base: const [], value: 'doing');
      c.field('b1', 'content', base: [ValueVersionId(editA.txId, 0), ValueVersionId(editB.txId, 0)], value: ChangeList.text('x'));
    });
    expect(engine.apply(fixture.state, tx).status, ApplyStatus.rejected);
    expect(writeStrictJsonString(fixture.state.canonicalSnapshot()), before);
    expect(fixture.state.block('b1').props, isEmpty);
  });

  test('LWW compares HLC numerically, not lexically: 999999 < 1000000', () {
    MergeState buildState({required bool bobFirst}) {
      final state = MergeState(
        schemas: BlockSchemaRegistry(
          properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.lww)],
        ),
      );
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final create = alice.build((c) {
        c.create('b1', 'task', props: {'status': 'todo'});
      });
      engine.apply(state, create);
      final created = ValueVersionId(create.txId, 0);

      // Lexically '999999-...' > '1000000-...', numerically it is smaller.
      final editA = alice.build((c) {
        c.field('b1', 'props.status', base: [created], value: 'doing', policy: 'lww');
      }, hlcMs: 999999);
      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
      final editB = bob.build(
        (c) {
          c.field('b1', 'props.status', base: [created], value: 'done', policy: 'lww');
        },
        alsoParents: [create.txId],
        hlcMs: 1000000,
      );
      engine.apply(state, bobFirst ? editB : editA);
      engine.apply(state, bobFirst ? editA : editB);
      return state;
    }

    for (final bobFirst in [false, true]) {
      final state = buildState(bobFirst: bobFirst);
      final heads = state.block('b1').prop('status').headKeys;
      expect(state.block('b1').prop('status').versions[heads.single]!.value, 'done', reason: 'numeric HLC order must place bob first regardless of delivery');
    }
  });

  test('StreamId is injective: parts must not start or end with "-"', () {
    expect(() => StreamId('a-', 'b'), throwsFormatException);
    expect(() => StreamId('a', '-b'), throwsFormatException);
    // parse is the inverse of canonical for every valid pair.
    final stream = StreamId('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    expect(StreamId.parse(stream.canonical), stream);
    // Ambiguous spellings are rejected outright instead of parsing to a
    // different pair than the writer intended.
    expect(() => StreamId.parse('a---b'), throwsFormatException);
    expect(() => StreamId.parse('a----b'), throwsFormatException);
  });

  test('a programmatically built transaction with a malformed order key is rejected, not thrown', () {
    final fixture = setupBlock();
    final before = writeStrictJsonString(fixture.state.canonicalSnapshot());
    final tx = SyncTransaction(
      streamId: fixture.bob.streamId,
      seq: 1,
      hlcKey: '3000-0000-a1b2c3d4',
      parents: [fixture.alice.currentId],
      changes: [
        // Bypasses the codec: the engine must still reject it cleanly.
        PlacementChange(blockId: 'b1', parentId: 'page1', orderKey: 'Not-Valid', base: [fixture.created], version: ValueVersionId(TransactionId(fixture.bob.streamId, 1), 0)),
      ],
    );
    final result = engine.apply(fixture.state, tx);
    expect(result.status, ApplyStatus.rejected);
    expect(writeStrictJsonString(fixture.state.canonicalSnapshot()), before);
  });

  test('create and delete of the same ID in one transaction is rejected atomically', () {
    final fixture = setupBlock();
    final before = writeStrictJsonString(fixture.state.canonicalSnapshot());
    final tx = fixture.bob.build((c) {
      c.create('n1', 'paragraph', parent: 'page1', order: 'q');
      c.delete('n1', base: const []);
    }, alsoParents: [fixture.alice.currentId]);
    final result = engine.apply(fixture.state, tx);
    expect(result.status, ApplyStatus.rejected);
    expect(writeStrictJsonString(fixture.state.canonicalSnapshot()), before);
    expect(fixture.state.blocks.containsKey('n1'), isFalse);
  });

  test('extension members cannot override known envelope or change members', () {
    expect(
      () => SyncTransaction(
        streamId: StreamId('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001'),
        seq: 1,
        hlcKey: '1000-0000-a1b2c3d4',
        extension: const {'seq': 99},
      ),
      throwsArgumentError,
    );
    expect(() => CreateBlockChange(blockId: 'b1', type: 'paragraph', orderKey: 'n', extension: const {'kind': 'teleport'}), throwsArgumentError);
  });

  test('malformed programmatic values are rejected by the domain boundary', () {
    expect(() => CreateBlockChange(blockId: 'b1', type: '', orderKey: 'n'), throwsFormatException);
    expect(() => CreateBlockChange(blockId: '', type: 'paragraph', orderKey: 'n'), throwsArgumentError);
    expect(() => CreateBlockChange(blockId: 'b1', type: 'paragraph', orderKey: 'n', content: ['plain string']), throwsFormatException);
    expect(
      () => FieldValueChange(
        blockId: 'b1',
        field: 'content',
        base: const [],
        version: ValueVersionId(TransactionId(StreamId('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001'), 1), 0),
        value: 'not inline',
        policy: 'conflict',
      ),
      throwsFormatException,
    );
  });

  group("unknown declared policy", () {
    test("an unknown merge policy is unsupported, not rejected (§3, §6)", () {
      final alice = TxFactory("aaaaaaaa-0000-4000-8000-000000000001", "00000000-1111-4000-8000-000000000001");
      final state = MergeState();
      final create = alice.build((c) {
        c.create("block-1", "paragraph");
      });
      expect(SyncV3MergeEngine().apply(state, create).status, ApplyStatus.applied);

      final exotic = alice.build((c) {
        c.field("block-1", "props.status", base: [], value: "x", policy: "crdt-auto");
      });
      final result = SyncV3MergeEngine().apply(state, exotic);
      expect(result.status, ApplyStatus.unsupported, reason: result.reason);
      expect(state.transactions.containsKey(exotic.txId.canonical), isFalse, reason: "unsupported transactions never apply partially (§3)");
    });
  });
}
