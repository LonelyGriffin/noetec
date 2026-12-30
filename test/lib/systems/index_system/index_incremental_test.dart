// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Incremental index apply (decisions-rationale.md §Local writer state and rebuildable index, openspec/reference/sync-transactions-v3.md §11): a local save
// and a sync round's merged suffix update ONLY the affected rows of the
// derived index and the normalized merge-state cache — never the whole
// history. These tests pin the contract:
// - incremental apply == full rebuild (canonicalSnapshot of the cached
//   state, search, backlinks, block queries, calendar, occurrences);
// - unaffected block rows stay byte-identical after later applies (stored
//   per-row proof, not timing);
// - a failed apply rolls back EVERYTHING (derived rows + cache + positions).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/index_system/index_store.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/merge_state_codec.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../sync_v3_system/sync_v3_harness.dart';

String _snapshotOf(MergeState state) => writeStrictJsonString(state.canonicalSnapshot(includeCoveredMetadata: false));

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('noetec-index-incremental-');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  /// A scenario touching every indexed structure: two pages + paragraph
  /// with a child, content edits (historical metadata), a concurrent field
  /// conflict, a reference property, a date property (calendar), a move of
  /// the paragraph WITH its child to the second page (structural
  /// propagation), a property delete, a tombstone, an explicit resolution,
  /// and an identity clash on the first page.
  ({List<SyncTransaction> txs, MergeState finalState}) buildScenario() {
    final engine = MergeEngine();
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
    final txs = <SyncTransaction>[];

    SyncTransaction apply(SyncTransaction tx) {
      expect(engine.apply(state, tx).status, ApplyStatus.applied);
      txs.add(tx);
      return tx;
    }

    final create = apply(
      alice.build((c) {
        c.create('page-1', 'page', props: {'title': 'one'});
        c.create('page-2', 'page', props: {'title': 'two'});
        c.create('para', 'paragraph', parent: 'page-1', order: 'a', content: ChangeList.text('alpha beta'));
        c.create('child', 'task', parent: 'para', order: 'a', props: {'deadline': '2026-03-04'}, content: ChangeList.text('child-text'));
        c.create('ref-block', 'paragraph', parent: 'page-1', order: 'b', props: {'link': 'para'}, content: ChangeList.text('see para'));
      }),
    );
    final edit = apply(alice.build((c) => c.field('para', 'content', base: [ValueVersionId(create.txId, 2)], value: ChangeList.text('alpha beta gamma'))));
    // Concurrent conflict on the child block.
    final bobChild = apply(
      bob.build(
        (c) => c.field('child', 'content', base: [ValueVersionId(create.txId, 3)], value: ChangeList.text('bob-child')),
        alsoParents: [create.txId],
      ),
    );
    apply(alice.build((c) => c.field('child', 'content', base: [ValueVersionId(create.txId, 3)], value: ChangeList.text('alice-child'))));
    // Structural: move 'para' (with its child) to page-2.
    apply(alice.build((c) => c.placement('para', parent: 'page-2', order: 'a', base: [ValueVersionId(create.txId, 2)])));
    // Property delete + tombstone + identity clash + explicit resolution.
    apply(alice.build((c) => c.deleteProperty('ref-block', 'link', base: [ValueVersionId(create.txId, 4)]), alsoParents: [edit.txId]));
    apply(alice.build((c) => c.delete('ref-block', base: [ValueVersionId(create.txId, 4)]), alsoParents: [edit.txId]));
    apply(bob.build((c) => c.create('page-1', 'heading', content: ChangeList.text('clash')), alsoParents: [create.txId]));
    final conflict = state.fieldConflicts.singleWhere((c) => c.blockId == 'child');
    apply(
      alice.build(
        (c) => c.resolveField('child', 'content', base: [for (final version in conflict.versions) version.version], value: ChangeList.text('resolved-child')),
        alsoParents: [bobChild.txId],
      ),
    );
    return (txs: txs, finalState: state);
  }

  Future<IndexSystem> openSystem(String name) async {
    final root = Directory(p.join(temp.path, name))..createSync(recursive: true);
    final system = IndexSystem(spawnWorkerIsolate: false);
    await system.openForVault(root.path);
    addTearDown(system.dispose);
    return system;
  }

  test('incremental apply produces the same index and cache as a full rebuild', () async {
    final scenario = buildScenario();

    final full = await openSystem('full');
    await full.rebuildFromState(scenario.finalState);

    final incr = await openSystem('incr');
    final running = MergeState();
    final engine = MergeEngine();
    for (final tx in scenario.txs) {
      expect(engine.apply(running, tx).status, ApplyStatus.applied);
      await incr.applyTransactions(state: running, applied: [tx]);
    }

    // The cached merge-state is identical to the full rebuild's cache and to
    // the live state itself.
    final fullCache = await full.loadMergeStateCache();
    final incrCache = await incr.loadMergeStateCache();
    expect(fullCache, isNotNull);
    expect(incrCache, isNotNull);
    expect(_snapshotOf(incrCache!), _snapshotOf(fullCache!), reason: 'the incremental cache equals the full-rebuild cache');
    expect(_snapshotOf(incrCache), _snapshotOf(scenario.finalState), reason: 'and it equals the live state itself');

    // Queries see the same world: search with structural page propagation,
    // backlinks, typed queries, calendar, occurrences.
    for (final (label, system) in [('full', full), ('incremental', incr)]) {
      expect(await system.search('gamma'), isNotEmpty, reason: '$label: moved content is searchable');
      expect((await system.search('resolved-child')).map((h) => h.pageId).toSet(), {'page-2'}, reason: '$label: the moved child propagated to page-2');
      expect(await system.backlinks('para'), isEmpty, reason: '$label: the reference property was deleted and the block retired');
      expect((await system.queryBlocks(const BlockQuery(type: 'task'))).map((h) => h.blockId), ['child'], reason: '$label: exactly the child task');
      expect((await system.calendarEntries(from: '2026-01-01', to: '2026-12-31')).map((e) => e.blockId), ['child'], reason: '$label: the date property projects to the calendar');
    }
    final fullOcc = await full.occurrencesOf('para');
    final incrOcc = await incr.occurrencesOf('para');
    expect(incrOcc.map((o) => o.homeBlockId), fullOcc.map((o) => o.homeBlockId), reason: 'occurrences match');
  });

  test('later applies never rewrite unaffected block rows', () async {
    final scenario = buildScenario();
    final incr = await openSystem('incr');
    final running = MergeState();
    final engine = MergeEngine();
    for (final tx in scenario.txs.take(3)) {
      expect(engine.apply(running, tx).status, ApplyStatus.applied);
      await incr.applyTransactions(state: running, applied: [tx]);
    }

    final dbPath = incr.indexFilePath!;
    Map<String, String> rowsByKey(String table, String keyColumn, String valueColumn) {
      final db = sqlite3.open(dbPath);
      try {
        return {for (final row in db.select('SELECT $keyColumn, $valueColumn FROM $table')) row[keyColumn] as String: row[valueColumn] as String};
      } finally {
        db.close();
      }
    }

    final blocksBefore = rowsByKey('merge_state_blocks', 'block_id', 'block_json');
    expect(blocksBefore, hasLength(5), reason: 'four created blocks... two pages + three children');

    // The remaining applies (structural move, deletes, clash, resolution).
    for (final tx in scenario.txs.skip(3)) {
      expect(engine.apply(running, tx).status, ApplyStatus.applied);
      await incr.applyTransactions(state: running, applied: [tx]);
    }

    // Stored per-row proof: unaffected block state is byte-identical.
    // Page-2 was never touched by ANY transaction of the scenario: its cache
    // row must be byte-identical too.
    expect(rowsByKey('merge_state_blocks', 'block_id', 'block_json')['page-2'], blocksBefore['page-2'], reason: 'an unaffected block row is never rewritten');
  });

  test('a failed incremental apply rolls back the whole operation', () async {
    final scenario = buildScenario();
    final incr = await openSystem('incr');
    final running = MergeState();
    final engine = MergeEngine();
    for (final tx in scenario.txs.take(2)) {
      expect(engine.apply(running, tx).status, ApplyStatus.applied);
      await incr.applyTransactions(state: running, applied: [tx]);
    }

    String dump(Database db, String table) => jsonEncode([for (final row in db.select('SELECT * FROM $table')) row]);
    final dbPath = incr.indexFilePath!;
    final before = () {
      final db = sqlite3.open(dbPath);
      try {
        return (blocks: dump(db, 'blocks'), cacheBlocks: dump(db, 'merge_state_blocks'));
      } finally {
        db.close();
      }
    }();

    // The third tx applied to the LIVE state but is delivered with a patch
    // that violates a table constraint (duplicate conflict primary key):
    // the store must roll back EVERYTHING, leaving index and cache as they
    // were. (A second connection is used only to inject the failing patch —
    // the bound system holds its own handle and stays idle.)
    final tx = scenario.txs[2];
    expect(engine.apply(running, tx).status, ApplyStatus.applied);
    const codec = MergeStateCodec();
    final store = IndexStore.open(dbPath);
    try {
      final conflict = IndexConflict(kind: 'field', blockId: 'child', field: 'content', versionsJson: '[]', detailJson: '{}');
      expect(
        () => store.applyIncremental(
          IndexIncrementalPatch(blockIds: const ['child'], conflicts: [conflict, conflict]),
          cache: MergeStateCachePatch(schemasJson: codec.encodeSchemasJson(running.schemas), upsertBlocks: {'child': codec.encodeBlockRow(running.blocks['child']!)}),
        ),
        throwsA(isA<Exception>()),
      );
    } finally {
      store.close();
    }

    final after = () {
      final db = sqlite3.open(dbPath);
      try {
        return (blocks: dump(db, 'blocks'), cacheBlocks: dump(db, 'merge_state_blocks'));
      } finally {
        db.close();
      }
    }();
    expect(after.blocks, before.blocks, reason: 'the failed apply rolled back the derived rows');
    expect(after.cacheBlocks, before.cacheBlocks, reason: 'the failed apply rolled back the cache block rows');
  });

  test('content-only apply preserves new identity-conflict records in the warm cache', () async {
    final scenario = buildScenario();
    final system = await openSystem('identity');
    final running = MergeState();
    final engine = MergeEngine();
    for (final tx in scenario.txs) {
      expect(engine.apply(running, tx).status, ApplyStatus.applied);
      await system.applyTransactions(state: running, applied: [tx]);
    }

    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final txId = TransactionId(alice.streamId, 8);
    final change = SyncTransaction(
      streamId: alice.streamId,
      seq: txId.seq,
      hlcKey: 'identity-content-only',
      parents: [TransactionId(alice.streamId, 7)],
      changes: [
        FieldValueChange(blockId: 'page-1', field: 'content', base: const [], version: ValueVersionId(txId, 0), value: ChangeList.text('retained-remotely'), policy: 'conflict'),
      ],
    );
    expect(engine.apply(running, change).status, ApplyStatus.applied);
    await system.applyTransactions(state: running, applied: [change]);
    final secondId = TransactionId(alice.streamId, 9);
    final second = SyncTransaction(
      streamId: alice.streamId,
      seq: secondId.seq,
      hlcKey: 'identity-content-only-2',
      parents: [TransactionId(alice.streamId, 8)],
      changes: [
        FieldValueChange(blockId: 'page-1', field: 'content', base: const [], version: ValueVersionId(secondId, 0), value: ChangeList.text('retained-again'), policy: 'conflict'),
      ],
    );
    expect(engine.apply(running, second).status, ApplyStatus.applied);
    await system.applyTransactions(state: running, applied: [second]);

    final cached = await system.loadMergeStateCache();
    expect(cached, isNotNull);
    expect(cached!.identityConflicts['page-1']!.retained['content']!.length, 2, reason: 'the content-only identity record survives warm restore');
  });
}
