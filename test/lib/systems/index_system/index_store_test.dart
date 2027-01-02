// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The derived index store against real SQLite (decisions-rationale.md §Local writer state and rebuildable index): versioned schema,
// replaceable content, computed queries
// (backlinks/LIKE search/property/calendar/occurrences), cached remote
// positions, and the discard-on-mismatch rule that makes index deletion
// safe. FTS5 is populated when the bundled SQLite provides it, while the
// case-sensitive LIKE predicate defines the query semantics.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/index_system/index_store.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

IndexSnapshot _snapshot({List<IndexBlock> extraBlocks = const [], List<IndexProperty> extraProperties = const []}) => IndexSnapshot(
  blocks: [
    IndexBlock(
      blockId: 'page-1',
      type: 'page',
      pageId: 'page-1',
      parentId: null,
      orderKey: 'n',
      placementVersion: 'v-page',
      createdTx: 'tx-page',
      retired: false,
      identityConflicted: false,
      text: '',
    ),
    IndexBlock(
      blockId: 'para-1',
      type: 'paragraph',
      pageId: 'page-1',
      parentId: 'page-1',
      orderKey: 'a',
      placementVersion: 'v-para',
      createdTx: 'tx-para',
      retired: false,
      identityConflicted: false,
      text: 'hello searchable world',
    ),
    IndexBlock(
      blockId: 'task-1',
      type: 'task',
      pageId: 'page-1',
      parentId: 'page-1',
      orderKey: 'b',
      placementVersion: 'v-task',
      createdTx: 'tx-task',
      retired: false,
      identityConflicted: false,
      text: 'do the thing',
    ),
    IndexBlock(
      blockId: 'gone-1',
      type: 'task',
      pageId: null,
      parentId: null,
      orderKey: null,
      placementVersion: null,
      createdTx: 'tx-gone',
      retired: true,
      identityConflicted: false,
      text: '',
    ),
    IndexBlock(
      blockId: 'hyph-1',
      type: 'paragraph',
      pageId: 'page-1',
      parentId: 'page-1',
      orderKey: 'c',
      placementVersion: 'v-hyph',
      createdTx: 'tx-hyph',
      retired: false,
      identityConflicted: false,
      text: 'foo-bar',
    ),
    ...extraBlocks,
  ],
  properties: [
    IndexProperty(blockId: 'task-1', key: 'status', value: 'doing', version: 'v-status', conflicted: false, deleted: false),
    IndexProperty(blockId: 'task-1', key: 'start', value: '2026-12-10', version: 'v-start', conflicted: false, deleted: false),
    IndexProperty(blockId: 'task-1', key: 'effort', value: 3, version: 'v-effort', conflicted: false, deleted: false),
    IndexProperty(blockId: 'para-1', key: 'mood', value: null, version: null, conflicted: true, deleted: false),
    // Not a date-typed key: never calendar material, even when date-shaped.
    IndexProperty(blockId: 'hyph-1', key: 'note', value: '2026-12-12', version: 'v-note', conflicted: false, deleted: false),
    // Date-typed key with an impossible date: rejected by real validation.
    IndexProperty(blockId: 'task-1', key: 'end', value: '2026-13-40', version: 'v-end', conflicted: false, deleted: false),
    // ISO-8601 datetime on a date-typed key normalizes to its date part.
    IndexProperty(blockId: 'task-1', key: 'deadline', value: '2026-12-24T10:30:00Z', version: 'v-deadline', conflicted: false, deleted: false),
    ...extraProperties,
  ],
  references: [
    IndexReference(sourceBlockId: 'para-1', target: 'page-1', kind: 'inline-ref', ordinal: 0),
    IndexReference(sourceBlockId: 'task-1', target: 'page-1', kind: 'property-ref', ordinal: 1),
    // A reference from a retired block: stored as provenance, but never a
    // backlink of the displayed tree.
    IndexReference(sourceBlockId: 'gone-1', target: 'page-1', kind: 'inline-ref', ordinal: 0),
  ],
  conflicts: [IndexConflict(kind: 'field', blockId: 'para-1', field: 'props.mood', versionsJson: '[]', detailJson: '{}')],
  tombstones: [IndexTombstone(blockId: 'gone-1', deleteVersion: 'v-del', baseJson: '[]', retired: true)],
  viewPlacements: [IndexViewPlacement(viewId: 'board', blockId: 'task-1', dataJson: '{"x":1}')],
);

void main() {
  test('open creates the schema; content queries and positions work on real SQLite', () {
    final tempDir = Directory.systemTemp.createTempSync('noetec-index-store-');
    final dbPath = p.join(tempDir.path, 'index.sqlite');
    try {
      final store = IndexStore.open(dbPath);
      expect(store.ftsAvailable, isA<bool>(), reason: 'FTS5 availability is detected from the bundled SQLite compile options');
      store.replaceAll(_snapshot());
      expect(store.blockCount, 5);

      // Backlinks by ID; retired sources are excluded.
      final backlinks = store.backlinks('page-1');
      expect(backlinks.map((link) => link.sourceBlockId), ['para-1', 'task-1']);
      expect(backlinks.first.sourcePageId, 'page-1');

      // Full-text search over displayed content. LIKE (case-sensitive
      // substring) is the reference semantics on every platform; FTS5 only
      // accelerates candidates.
      final hits = store.search('searchable');
      expect(hits.single.blockId, 'para-1');
      expect(store.search('thing').single.blockId, 'task-1');
      expect(store.search('SEARCHABLE'), isEmpty, reason: 'matching is case-sensitive everywhere');
      expect(store.search('searchable world').single.blockId, 'para-1');

      // LIKE-reference semantics through queryBlocks as well.
      expect(store.queryBlocks(const BlockQuery(text: 'searchable world')).single.blockId, 'para-1');
      expect(store.queryBlocks(const BlockQuery(text: 'SEARCHABLE')), isEmpty, reason: 'case-sensitive substring in computed queries too');

      // Sub-token substrings: 'ell' matches 'hello' — the LIKE-only
      // predicate preserves these on every platform (an FTS pre-filter
      // would lose them). This machine runs real SQLite with FTS5
      // available, so this exercises the exact production path.
      expect(store.search('ell').map((hit) => hit.blockId), ['para-1']);
      expect(store.queryBlocks(const BlockQuery(text: 'ell')).map((hit) => hit.blockId), ['para-1']);

      // FTS tokenization must not widen results: 'foo bar' never matches
      // 'foo-bar' (case- and punctuation-exact substring everywhere).
      expect(store.search('foo bar'), isEmpty, reason: 'LIKE reference predicate does not widen to FTS token matches');
      expect(store.search('foo-bar').single.blockId, 'hyph-1');
      expect(store.queryBlocks(const BlockQuery(text: 'foo bar')), isEmpty);
      expect(store.queryBlocks(const BlockQuery(text: 'foo-bar')).single.blockId, 'hyph-1');

      // Typed property queries (built-in and user props).
      final tasks = store.queryBlocks(const BlockQuery(type: 'task', props: {'status': 'doing'}));
      expect(tasks.single.blockId, 'task-1');
      expect(store.queryBlocks(const BlockQuery(props: {'effort': 3})).single.blockId, 'task-1');
      expect(store.queryBlocks(const BlockQuery(props: {'status': 'done'})), isEmpty);
      expect(store.queryBlocks(const BlockQuery(text: 'searchable')).single.blockId, 'para-1');

      // Calendar over explicit date-typed keys only.
      final december = store.calendarEntries(from: '2026-12-01', to: '2026-12-31');
      expect(december.map((entry) => '${entry.blockId}:${entry.propKey}:${entry.date}'), ['task-1:start:2026-12-10', 'task-1:deadline:2026-12-24']);
      expect(december.every((entry) => entry.blockId == 'task-1'), isTrue);
      expect(
        december.any((entry) => entry.propKey == 'note' || entry.date == '2026-12-12'),
        isFalse,
        reason: 'a non-date-typed key is never calendar material, even when date-shaped',
      );
      expect(december.any((entry) => entry.propKey == 'end'), isFalse, reason: 'an impossible date (2026-13-40) is rejected by real validation');
      expect(store.calendarEntries(from: '2027-01-01', to: '2027-01-31'), isEmpty);

      // Occurrences: ref block resolves to the target's home block.
      final refOccurrences = store.occurrencesOf('para-1');
      expect(refOccurrences.single.homeBlockId, 'page-1');

      // Content replacement preserves cached positions.
      store.savePositions([
        IndexStreamPosition(streamId: 'u--d', lastVerifiedSeq: 7, segmentId: 'seg-7', firstSeq: 6, contentHash: 'a' * 64, coveredBytes: 10, isActive: false, suspended: false),
      ]);
      store.replaceAll(_snapshot());
      expect(store.positions().single.lastVerifiedSeq, 7, reason: 'a content rebuild keeps the rollback-protection knowledge');
      expect(store.blockCount, 5);

      store.close();
      final reopened = IndexStore.open(dbPath);
      expect(reopened.blockCount, 5, reason: 'the index survives a close/reopen cycle');
      reopened.close();
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('query-block occurrences are computed from the stored query spec', () {
    final tempDir = Directory.systemTemp.createTempSync('noetec-index-store-');
    final dbPath = p.join(tempDir.path, 'index.sqlite');
    try {
      final store = IndexStore.open(dbPath);
      IndexBlock queryBlock(String id) => IndexBlock(
        blockId: id,
        type: 'query',
        pageId: 'page-1',
        parentId: 'page-1',
        orderKey: 'c',
        placementVersion: 'v-$id',
        createdTx: 'tx-$id',
        retired: false,
        identityConflicted: false,
        text: '',
      );
      final snapshot = _snapshot(
        extraBlocks: [queryBlock('query-1'), queryBlock('query-badjson'), queryBlock('query-badtype'), queryBlock('query-empty')],
        extraProperties: [
          IndexProperty(
            blockId: 'query-1',
            key: 'query',
            value: {
              'type': 'task',
              'props': {'status': 'doing'},
            },
            version: 'v-spec',
            conflicted: false,
            deleted: false,
          ),
          IndexProperty(blockId: 'query-badjson', key: 'query', value: 'not-json{', version: 'v-badjson', conflicted: false, deleted: false),
          IndexProperty(blockId: 'query-badtype', key: 'query', value: {'type': 42, 'text': 7, 'props': 'nope'}, version: 'v-badtype', conflicted: false, deleted: false),
          IndexProperty(blockId: 'query-empty', key: 'query', value: 'null', version: 'v-empty', conflicted: false, deleted: false),
        ],
      );
      store.replaceAll(snapshot);

      final occurrences = store.occurrencesOf('query-1');
      expect(occurrences.map((occurrence) => occurrence.homeBlockId), [
        'task-1',
      ], reason: 'query results are computed and lead to the home block — never materialized into the tree');

      // Malformed specs never crash the worker and never match.
      expect(store.occurrencesOf('query-badjson'), isEmpty);
      expect(store.occurrencesOf('query-badtype'), isEmpty);
      // A spec that is JSON but not an object is simply absent.
      expect(store.occurrencesOf('query-empty'), isEmpty);
      store.close();
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('schema mismatch discards; deleteIndexFiles removes only the cache file', () {
    final tempDir = Directory.systemTemp.createTempSync('noetec-index-store-');
    final dbPath = p.join(tempDir.path, 'index.sqlite');
    try {
      final store = IndexStore.open(dbPath);
      store.close();

      // Simulate an index written by a newer/older build.
      final raw = sqlite3.open(dbPath);
      raw.execute('PRAGMA user_version = 999;');
      raw.close();

      expect(() => IndexStore.open(dbPath), throwsA(isA<IndexUnusableException>()));

      IndexStore.deleteIndexFiles(dbPath);
      expect(File(dbPath).existsSync(), isFalse);
      final fresh = IndexStore.open(dbPath);
      expect(fresh.blockCount, 0, reason: 'a discarded index comes back empty and rebuildable');
      fresh.close();
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('same-zero malformed tables and indexes rebuild without touching irreplaceable state', () {
    final tempDir = Directory.systemTemp.createTempSync('noetec-index-shape-');
    final vault = p.join(tempDir.path, 'vault');
    final dbPath = p.join(vault, '.noetec', 'cache', 'index.sqlite');
    final writerPath = p.join(vault, '.noetec', 'state.sqlite');
    final branchPath = p.join(vault, '.noetec', 'unsaved-branch.bin');
    final journalPath = p.join(vault, '.sync', 'streams', 'owner--device', 'seg-1.active.jsonl');
    try {
      for (final path in [writerPath, branchPath, journalPath]) {
        File(path).createSync(recursive: true);
      }
      File(writerPath).writeAsStringSync('irreplaceable writer bytes');
      File(branchPath).writeAsStringSync('unsaved branch bytes');
      File(journalPath).writeAsStringSync('signed journal bytes');

      final mutations = <void Function(Database)>[
        (db) => db.execute('DROP TABLE block_text'),
        (db) {
          db.execute('DROP TABLE blocks');
          db.execute('''
            CREATE TABLE blocks (
              block_id TEXT PRIMARY KEY,
              type TEXT NOT NULL,
              page_id TEXT,
              parent_id TEXT,
              order_key TEXT,
              placement_version TEXT,
              created_tx TEXT NOT NULL,
              retired INTEGER NOT NULL,
              identity_conflicted INTEGER NOT NULL DEFAULT 0
            )
          ''');
        },
        (db) {
          db.execute('DROP INDEX idx_blocks_page');
          db.execute('CREATE INDEX idx_blocks_page ON blocks (type)');
        },
      ];

      for (final mutate in mutations) {
        IndexStore.open(dbPath).close();
        final db = sqlite3.open(dbPath);
        expect(db.select('PRAGMA user_version;').first.columnAt(0), 0);
        mutate(db);
        db.close();

        expect(() => IndexStore.open(dbPath), throwsA(isA<IndexUnusableException>()));
        IndexStore.deleteIndexFiles(dbPath);
        expect(File(writerPath).readAsStringSync(), 'irreplaceable writer bytes');
        expect(File(branchPath).readAsStringSync(), 'unsaved branch bytes');
        expect(File(journalPath).readAsStringSync(), 'signed journal bytes');

        final rebuilt = IndexStore.open(dbPath);
        expect(rebuilt.blockCount, 0);
        rebuilt.close();
      }
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('a tampered cache meta row fails its integrity check', () {
    final tempDir = Directory.systemTemp.createTempSync('noetec-index-store-');
    final dbPath = p.join(tempDir.path, 'index.sqlite');
    try {
      final store = IndexStore.open(dbPath);
      store.replaceAll(_snapshot());
      store.close();

      final raw = sqlite3.open(dbPath);
      raw.execute('UPDATE merge_state_meta SET stream_heads_json = ?', ['{"tampered":true}']);
      raw.close();

      final reopened = IndexStore.open(dbPath);
      expect(reopened.mergeStateCacheRows(), isNull, reason: 'meta integrity failure means no warm cache and a safe full replay');
      reopened.close();
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  });
}
