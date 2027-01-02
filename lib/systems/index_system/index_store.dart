// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Rebuildable cache in `.noetec/cache/index.sqlite`; never contains writer
// state and never lives in `.sync`. Cache rows, derived rows and stream
// positions commit in one SQL transaction. Unknown schemas are discarded.
//
// Database handles stay on the worker isolate. Search uses case-sensitive SQL
// LIKE for consistent substring and non-ASCII semantics; FTS5 is populated as
// a future accelerator but is not queried directly.

import 'dart:convert';
import 'dart:io';

import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/sqlite_schema_validation.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/sync_system/merge_state_codec.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

class IndexException implements Exception {
  IndexException(this.message);

  final String message;

  @override
  String toString() => 'IndexException: $message';
}

/// The index file exists but its marker or complete structure is unsupported.
/// The index is fully rebuildable, so the caller discards the file and recreates
/// it — the opposite of writer state, where every mismatch stops the open.
class IndexUnusableException extends IndexException {
  IndexUnusableException(super.message);
}

/// Synchronous store of the derived index. See the library comment for the
/// isolation contract.
final class IndexStore {
  IndexStore._(this._db, this.path);

  /// Fixed marker for the mutable pre-RC development schema. Full structural
  /// validation decides whether this disposable database must be rebuilt.
  static const int developmentSchemaMarker = 0;

  final Database _db;

  /// Absolute path of the underlying `index.sqlite` file.
  final String path;

  /// The index file for a vault root, always under `.noetec/cache`.
  static String indexFilePathFor(String vaultRoot) => p.join(vaultRoot, '.noetec', 'cache', 'index.sqlite');

  static void _assertLocalPath(String indexFilePath) {
    final segments = p.split(p.normalize(indexFilePath));
    if (segments.contains('.sync')) {
      throw ArgumentError.value(indexFilePath, 'indexFilePath', 'the derived index is local-only and must never live inside .sync');
    }
  }

  /// `true` when the bundled SQLite was compiled with FTS5. The FTS table
  /// is created and populated only then; it is NOT used for query filtering
  /// (see the library comment) — only as a future accelerator index.
  late final bool ftsAvailable = () {
    final options = _db.select('PRAGMA compile_options');
    return options.any((row) => (row['compile_options'] as String).contains('ENABLE_FTS5'));
  }();

  /// Opens the index database, creating it when missing. Throws
  /// [IndexUnusableException] for a nonzero development marker or any mismatch
  /// in required structure — the caller deletes only this disposable file via
  /// [deleteIndexFiles] and opens again for a clean rebuild.
  static IndexStore open(String indexFilePath) {
    _assertLocalPath(indexFilePath);
    final existed = File(indexFilePath).existsSync();
    if (!existed) {
      Directory(p.dirname(indexFilePath)).createSync(recursive: true);
    }
    final db = sqlite3.open(indexFilePath);
    try {
      _configurePragmas(db);
      if (!existed) {
        db.execute('PRAGMA user_version = $developmentSchemaMarker;');
        createSchema(db);
      }
      _checkSchema(db);
      final store = IndexStore._(db, indexFilePath);
      store._ensureFts();
      return store;
    } on IndexUnusableException {
      db.close();
      rethrow;
    } on SqliteException catch (error) {
      db.close();
      throw IndexUnusableException('file at $indexFilePath is not a usable SQLite database (${error.message}); the index is rebuildable and will be recreated');
    } on Object {
      db.close();
      rethrow;
    }
  }

  /// Deletes the index database (and its WAL/SHM companions) — the safe,
  /// supported reset. Only the disposable cache is touched; writer state,
  /// the journal are never in this directory.
  static void deleteIndexFiles(String indexFilePath) {
    for (final candidate in [indexFilePath, '$indexFilePath-wal', '$indexFilePath-shm', '$indexFilePath-journal']) {
      final file = File(candidate);
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
  }

  static void _configurePragmas(Database db) {
    db
      ..execute('PRAGMA busy_timeout = 5000;')
      ..execute('PRAGMA foreign_keys = ON;')
      ..execute('PRAGMA journal_mode = WAL;')
      // LIKE is the reference text predicate: case-sensitive, so results
      // never depend on the SQLite default (ASCII case-insensitive).
      ..execute('PRAGMA case_sensitive_like = ON;')
      // A rebuildable cache: durability beyond a device crash is pointless,
      // so commits may skip the extra fsync (writer state uses FULL).
      ..execute('PRAGMA synchronous = NORMAL;');
  }

  static void _checkSchema(Database db) {
    final marker = db.select('PRAGMA user_version;').first.columnAt(0) as int;
    if (marker != developmentSchemaMarker) {
      throw IndexUnusableException('index development marker $marker is unsupported (expected $developmentSchemaMarker); the disposable index will be rebuilt');
    }
    try {
      validateSqliteSchema(db, tables: _tableShapes, indexes: _indexDefinitions);
    } on FormatException catch (error) {
      throw IndexUnusableException('index structure is invalid: $error; the disposable index will be rebuilt');
    }
    final cacheMeta = db.select('SELECT id FROM merge_state_meta');
    if (cacheMeta.length > 1 || cacheMeta.any((row) => row['id'] != 1)) {
      throw IndexUnusableException('index merge-state metadata violates its singleton invariant');
    }
  }

  /// Creates the FTS5 mirror table when the bundled SQLite supports it.
  /// The table is POPULATED with every rebuild but never queried yet: it
  /// exists so a future accelerator (gated by profiling, always
  /// re-filtered by the LIKE predicate) has its index in place.
  void _ensureFts() {
    if (!ftsAvailable) {
      return;
    }
    _db.execute('CREATE VIRTUAL TABLE IF NOT EXISTS block_fts USING fts5(block_id UNINDEXED, text)');
  }

  static const Map<String, SqliteTableShape> _tableShapes = {
    'meta': (
      columns: ['key', 'value'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS meta (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''',
    ),
    'blocks': (
      columns: ['block_id', 'type', 'page_id', 'parent_id', 'order_key', 'placement_version', 'created_tx', 'retired', 'identity_conflicted'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS blocks (
          block_id TEXT PRIMARY KEY,
          type TEXT NOT NULL,
          page_id TEXT,
          parent_id TEXT,
          order_key TEXT,
          placement_version TEXT,
          created_tx TEXT NOT NULL,
          retired INTEGER NOT NULL DEFAULT 0,
          identity_conflicted INTEGER NOT NULL DEFAULT 0
        )
      ''',
    ),
    'block_text': (
      columns: ['block_id', 'text'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS block_text (
          block_id TEXT PRIMARY KEY,
          text TEXT NOT NULL
        )
      ''',
    ),
    'properties': (
      columns: ['block_id', 'key', 'value_json', 'value_kind', 'value_text', 'value_number', 'value_date', 'version', 'conflicted', 'deleted'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS properties (
          block_id TEXT NOT NULL,
          key TEXT NOT NULL,
          value_json TEXT NOT NULL,
          value_kind TEXT NOT NULL,
          value_text TEXT,
          value_number REAL,
          value_date TEXT,
          version TEXT,
          conflicted INTEGER NOT NULL DEFAULT 0,
          deleted INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (block_id, key)
        )
      ''',
    ),
    'block_references': (
      columns: ['source_block', 'target', 'kind', 'ordinal'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS block_references (
          source_block TEXT NOT NULL,
          target TEXT NOT NULL,
          kind TEXT NOT NULL,
          ordinal INTEGER NOT NULL
        )
      ''',
    ),
    'conflicts': (
      columns: ['kind', 'block_id', 'field', 'versions_json', 'detail_json'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS conflicts (
          kind TEXT NOT NULL,
          block_id TEXT NOT NULL,
          field TEXT NOT NULL,
          versions_json TEXT NOT NULL,
          detail_json TEXT NOT NULL,
          PRIMARY KEY (kind, block_id, field)
        )
      ''',
    ),
    'tombstones': (
      columns: ['block_id', 'delete_version', 'base_json', 'retired'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS tombstones (
          block_id TEXT PRIMARY KEY,
          delete_version TEXT NOT NULL,
          base_json TEXT NOT NULL,
          retired INTEGER NOT NULL DEFAULT 0
        )
      ''',
    ),
    'blobs': (
      columns: ['hash', 'block_id', 'size', 'mime', 'name', 'available'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS blobs (
          hash TEXT NOT NULL,
          block_id TEXT NOT NULL,
          size INTEGER NOT NULL,
          mime TEXT,
          name TEXT,
          available INTEGER NOT NULL DEFAULT 0
        )
      ''',
    ),
    'segments': (
      columns: ['stream_id', 'segment_id', 'first_seq', 'last_seq', 'file_hash', 'sealed', 'covered_bytes'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS segments (
          stream_id TEXT NOT NULL,
          segment_id TEXT NOT NULL,
          first_seq INTEGER NOT NULL,
          last_seq INTEGER NOT NULL,
          file_hash TEXT NOT NULL,
          sealed INTEGER NOT NULL DEFAULT 0,
          covered_bytes INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (stream_id, segment_id)
        )
      ''',
    ),
    'streams': (
      columns: ['stream_id', 'last_verified_seq', 'segment_id', 'first_seq', 'content_hash', 'covered_bytes', 'is_active', 'suspended'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS streams (
          stream_id TEXT PRIMARY KEY,
          last_verified_seq INTEGER NOT NULL,
          segment_id TEXT NOT NULL,
          first_seq INTEGER NOT NULL,
          content_hash TEXT NOT NULL,
          covered_bytes INTEGER NOT NULL DEFAULT 0,
          is_active INTEGER NOT NULL DEFAULT 0,
          suspended INTEGER NOT NULL DEFAULT 0
        )
      ''',
    ),
    'view_placements': (
      columns: ['view_id', 'block_id', 'data_json'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS view_placements (
          view_id TEXT NOT NULL,
          block_id TEXT NOT NULL,
          data_json TEXT NOT NULL,
          PRIMARY KEY (view_id, block_id)
        )
      ''',
    ),
    'merge_state_meta': (
      columns: ['id', 'development_marker', 'schemas_json', 'identity_conflicts_json', 'stream_heads_json', 'meta_hash', 'saved_at_ms'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS merge_state_meta (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          development_marker TEXT NOT NULL,
          schemas_json TEXT NOT NULL,
          identity_conflicts_json TEXT NOT NULL,
          stream_heads_json TEXT NOT NULL,
          meta_hash TEXT NOT NULL,
          saved_at_ms INTEGER NOT NULL
        )
      ''',
    ),
    'merge_state_blocks': (
      columns: ['block_id', 'row_hash', 'block_json'],
      createSql: '''
        CREATE TABLE IF NOT EXISTS merge_state_blocks (
          block_id TEXT PRIMARY KEY,
          row_hash TEXT NOT NULL,
          block_json TEXT NOT NULL
        )
      ''',
    ),
  };

  static const Map<String, String> _indexDefinitions = {
    'idx_blocks_page': 'CREATE INDEX IF NOT EXISTS idx_blocks_page ON blocks (page_id)',
    'idx_blocks_type': 'CREATE INDEX IF NOT EXISTS idx_blocks_type ON blocks (type)',
    'idx_properties_query': 'CREATE INDEX IF NOT EXISTS idx_properties_query ON properties (key, value_kind, value_text, value_number, value_date)',
    'idx_block_references_target': 'CREATE INDEX IF NOT EXISTS idx_block_references_target ON block_references (target)',
    'idx_blobs_hash': 'CREATE INDEX IF NOT EXISTS idx_blobs_hash ON blobs (hash)',
  };

  /// Creates the index schema. Called by [open] on first creation.
  static void createSchema(Database db) {
    for (final table in _tableShapes.values) {
      db.execute(table.createSql);
    }
    for (final statement in _indexDefinitions.values) {
      db.execute(statement);
    }
  }

  // ------------------------------------------------------------- lifecycle

  /// Atomically replaces derived tables, preserving stream positions and
  /// clearing any merge-state cache not supplied by the caller.
  void replaceAll(IndexSnapshot snapshot) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      _replaceDerivedTables(snapshot);
      _clearCacheRows();
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// Atomically replaces derived rows, [cache] and optional [positions].
  /// Positions can never advance beyond the cached state.
  void commitRebuild(IndexSnapshot snapshot, {required MergeStateCacheRows cache, List<IndexStreamPosition> positions = const []}) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      _replaceDerivedTables(snapshot);
      _writeCacheRows(cache);
      if (positions.isNotEmpty) {
        _replacePositions(positions);
      }
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// Atomically applies [patch] and optional [positions] to derived rows and
  /// the merge-state cache.
  void applyIncremental(IndexIncrementalPatch patch, {required MergeStateCachePatch cache, List<IndexStreamPosition> positions = const []}) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final fts = ftsAvailable;
      for (final blockId in patch.blockIds) {
        _deleteBlockRows(blockId, fts: fts);
      }
      for (final block in patch.blocks) {
        _insertBlockRows(block, fts: fts);
      }
      for (final prop in patch.properties) {
        final kind = _valueKind(prop.value);
        _db.execute(
          'INSERT INTO properties (block_id, key, value_json, value_kind, value_text, value_number, value_date, version, conflicted, deleted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            prop.blockId,
            prop.key,
            _encodeJson(prop.value),
            kind,
            prop.value is String ? prop.value : null,
            prop.value is num ? (prop.value as num).toDouble() : (prop.value is bool ? ((prop.value as bool) ? 1.0 : 0.0) : null),
            normalizeDateColumn(prop.key, prop.value),
            prop.version,
            prop.conflicted ? 1 : 0,
            prop.deleted ? 1 : 0,
          ],
        );
      }
      for (final ref in patch.references) {
        _db.execute('INSERT INTO block_references (source_block, target, kind, ordinal) VALUES (?, ?, ?, ?)', [ref.sourceBlockId, ref.target, ref.kind, ref.ordinal]);
      }
      for (final tombstone in patch.tombstones) {
        _db.execute('INSERT INTO tombstones (block_id, delete_version, base_json, retired) VALUES (?, ?, ?, ?)', [
          tombstone.blockId,
          tombstone.deleteVersion,
          tombstone.baseJson,
          tombstone.retired ? 1 : 0,
        ]);
      }
      for (final blob in patch.blobs) {
        _db.execute('INSERT INTO blobs (hash, block_id, size, mime, name, available) VALUES (?, ?, ?, ?, ?, ?)', [
          blob.hash,
          blob.blockId,
          blob.size,
          blob.mime,
          blob.name,
          blob.available ? 1 : 0,
        ]);
      }
      for (final placement in patch.viewPlacements) {
        _db.execute('INSERT INTO view_placements (view_id, block_id, data_json) VALUES (?, ?, ?)', [placement.viewId, placement.blockId, placement.dataJson]);
      }
      for (final segment in patch.segments) {
        _db.execute(
          'INSERT INTO segments (stream_id, segment_id, first_seq, last_seq, file_hash, sealed, covered_bytes) VALUES (?, ?, ?, ?, ?, ?, ?) '
          'ON CONFLICT(stream_id, segment_id) DO UPDATE SET first_seq = excluded.first_seq, last_seq = excluded.last_seq, file_hash = excluded.file_hash, sealed = excluded.sealed, covered_bytes = excluded.covered_bytes',
          [segment.streamId, segment.segmentId, segment.firstSeq, segment.lastSeq, segment.fileHash, segment.sealed ? 1 : 0, segment.coveredBytes],
        );
      }
      if (patch.replaceAllConflicts) {
        _db.execute('DELETE FROM conflicts');
      } else {
        for (final blockId in patch.blockIds) {
          _db.execute("DELETE FROM conflicts WHERE kind = 'field' AND block_id = ?", [blockId]);
        }
      }
      for (final conflict in patch.conflicts) {
        _db.execute('INSERT INTO conflicts (kind, block_id, field, versions_json, detail_json) VALUES (?, ?, ?, ?, ?)', [
          conflict.kind,
          conflict.blockId,
          conflict.field,
          conflict.versionsJson,
          conflict.detailJson,
        ]);
      }
      // The normalized merge-state cache: only the rows of this apply.
      _db.execute(
        'INSERT INTO merge_state_meta (id, development_marker, schemas_json, identity_conflicts_json, stream_heads_json, meta_hash, saved_at_ms) VALUES (1, ?, ?, COALESCE((SELECT identity_conflicts_json FROM merge_state_meta WHERE id = 1), \'{}\'), ?, ?, ?) '
        'ON CONFLICT(id) DO UPDATE SET schemas_json = excluded.schemas_json, stream_heads_json = excluded.stream_heads_json, meta_hash = excluded.meta_hash, saved_at_ms = excluded.saved_at_ms',
        [
          MergeStateCodec.formatMarker,
          cache.schemasJson,
          _encodeJson(cache.streamHeads),
          _cacheMetaHash(cache.schemasJson, cache.identityConflictsJson ?? '{}', _encodeJson(cache.streamHeads)),
          DateTime.now().millisecondsSinceEpoch,
        ],
      );
      if (cache.identityConflictsJson != null) {
        _db.execute('UPDATE merge_state_meta SET identity_conflicts_json = ? WHERE id = 1', [cache.identityConflictsJson]);
      }
      for (final entry in cache.upsertBlocks.entries) {
        _db.execute(
          'INSERT INTO merge_state_blocks (block_id, row_hash, block_json) VALUES (?, ?, ?) ON CONFLICT(block_id) DO UPDATE SET row_hash = excluded.row_hash, block_json = excluded.block_json',
          [entry.key, MergeStateCodec.hashOf(entry.value), entry.value],
        );
      }
      _setMeta('indexed_at_ms', '${DateTime.now().millisecondsSinceEpoch}');
      _setMeta('schema_snapshot', patch.schemaSnapshotJson);
      if (positions.isNotEmpty) {
        _replacePositions(positions);
      }
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  void _deleteBlockRows(String blockId, {required bool fts}) {
    _db.execute('DELETE FROM blocks WHERE block_id = ?', [blockId]);
    _db.execute('DELETE FROM block_text WHERE block_id = ?', [blockId]);
    if (fts) {
      _db.execute('DELETE FROM block_fts WHERE block_id = ?', [blockId]);
    }
    _db.execute('DELETE FROM properties WHERE block_id = ?', [blockId]);
    _db.execute('DELETE FROM block_references WHERE source_block = ?', [blockId]);
    _db.execute('DELETE FROM tombstones WHERE block_id = ?', [blockId]);
    _db.execute('DELETE FROM blobs WHERE block_id = ?', [blockId]);
    _db.execute('DELETE FROM view_placements WHERE block_id = ?', [blockId]);
  }

  void _insertBlockRows(IndexBlock block, {required bool fts}) {
    _db.execute(
      'INSERT INTO blocks (block_id, type, page_id, parent_id, order_key, placement_version, created_tx, retired, identity_conflicted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [block.blockId, block.type, block.pageId, block.parentId, block.orderKey, block.placementVersion, block.createdTx, block.retired ? 1 : 0, block.identityConflicted ? 1 : 0],
    );
    _db.execute('INSERT INTO block_text (block_id, text) VALUES (?, ?)', [block.blockId, block.text]);
    if (fts && block.text.isNotEmpty) {
      _db.execute('INSERT INTO block_fts (block_id, text) VALUES (?, ?)', [block.blockId, block.text]);
    }
  }

  // ------------------------------------------------------ merge-state cache

  String _cacheMetaHash(String schemasJson, String identityConflictsJson, String streamHeadsJson) =>
      MergeStateCodec.hashOf(_encodeJson([schemasJson, identityConflictsJson, streamHeadsJson]));

  void _writeCacheRows(MergeStateCacheRows cache) {
    _db.execute('DELETE FROM merge_state_blocks');
    _db.execute('DELETE FROM merge_state_meta');
    _db.execute(
      'INSERT INTO merge_state_meta (id, development_marker, schemas_json, identity_conflicts_json, stream_heads_json, meta_hash, saved_at_ms) VALUES (1, ?, ?, ?, ?, ?, ?)',
      [
        MergeStateCodec.formatMarker,
        cache.schemasJson,
        cache.identityConflictsJson,
        _encodeJson(cache.streamHeads),
        _cacheMetaHash(cache.schemasJson, cache.identityConflictsJson, _encodeJson(cache.streamHeads)),
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
    for (final entry in cache.blocks.entries) {
      _db.execute('INSERT INTO merge_state_blocks (block_id, row_hash, block_json) VALUES (?, ?, ?)', [entry.key, MergeStateCodec.hashOf(entry.value), entry.value]);
    }
  }

  void _clearCacheRows() {
    _db.execute('DELETE FROM merge_state_blocks');
    _db.execute('DELETE FROM merge_state_meta');
  }

  /// The cached merge-state rows, or `null` when absent. Every row payload
  /// is integrity-checked against its stored hash and the meta row's format
  /// version BEFORE the caller decodes anything; a mismatch means "no cache"
  /// (the caller clears the rows and fully materializes).
  MergeStateCacheRows? mergeStateCacheRows() {
    final meta = _db.select('SELECT development_marker, schemas_json, identity_conflicts_json, stream_heads_json, meta_hash FROM merge_state_meta WHERE id = 1');
    if (meta.isEmpty) {
      return null;
    }
    final metaRow = meta.first;
    if (metaRow['development_marker'] != MergeStateCodec.formatMarker) {
      return null;
    }
    if (metaRow['meta_hash'] != _cacheMetaHash(metaRow['schemas_json'] as String, metaRow['identity_conflicts_json'] as String, metaRow['stream_heads_json'] as String)) {
      return null;
    }
    final blocks = <String, String>{};
    for (final row in _db.select('SELECT block_id, row_hash, block_json FROM merge_state_blocks')) {
      final json = row['block_json'] as String;
      if (row['row_hash'] != MergeStateCodec.hashOf(json)) {
        return null;
      }
      blocks[row['block_id'] as String] = json;
    }
    return MergeStateCacheRows(
      schemasJson: metaRow['schemas_json'] as String,
      identityConflictsJson: metaRow['identity_conflicts_json'] as String,
      blocks: blocks,
      streamHeads: {for (final entry in (jsonDecode(metaRow['stream_heads_json'] as String) as Map<String, dynamic>).entries) entry.key: entry.value as int},
    );
  }

  /// Removes the cached merge-state rows (part of the disposable cache;
  /// writer state and stream positions are untouched).
  void clearMergeStateCache() {
    _clearCacheRows();
  }

  void _replaceDerivedTables(IndexSnapshot snapshot) {
    final fts = ftsAvailable;
    for (final table in const ['blocks', 'block_text', 'properties', 'block_references', 'conflicts', 'tombstones', 'blobs', 'segments', 'view_placements']) {
      _db.execute('DELETE FROM $table');
    }
    if (fts) {
      _db.execute('DELETE FROM block_fts');
    }

    for (final block in snapshot.blocks) {
      _insertBlockRows(block, fts: fts);
    }
    for (final prop in snapshot.properties) {
      final kind = _valueKind(prop.value);
      _db.execute(
        'INSERT INTO properties (block_id, key, value_json, value_kind, value_text, value_number, value_date, version, conflicted, deleted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          prop.blockId,
          prop.key,
          _encodeJson(prop.value),
          kind,
          prop.value is String ? prop.value : null,
          prop.value is num ? (prop.value as num).toDouble() : (prop.value is bool ? ((prop.value as bool) ? 1.0 : 0.0) : null),
          normalizeDateColumn(prop.key, prop.value),
          prop.version,
          prop.conflicted ? 1 : 0,
          prop.deleted ? 1 : 0,
        ],
      );
    }
    for (final ref in snapshot.references) {
      _db.execute('INSERT INTO block_references (source_block, target, kind, ordinal) VALUES (?, ?, ?, ?)', [ref.sourceBlockId, ref.target, ref.kind, ref.ordinal]);
    }
    for (final conflict in snapshot.conflicts) {
      _db.execute('INSERT INTO conflicts (kind, block_id, field, versions_json, detail_json) VALUES (?, ?, ?, ?, ?)', [
        conflict.kind,
        conflict.blockId,
        conflict.field,
        conflict.versionsJson,
        conflict.detailJson,
      ]);
    }
    for (final tombstone in snapshot.tombstones) {
      _db.execute('INSERT INTO tombstones (block_id, delete_version, base_json, retired) VALUES (?, ?, ?, ?)', [
        tombstone.blockId,
        tombstone.deleteVersion,
        tombstone.baseJson,
        tombstone.retired ? 1 : 0,
      ]);
    }
    for (final blob in snapshot.blobs) {
      _db.execute('INSERT INTO blobs (hash, block_id, size, mime, name, available) VALUES (?, ?, ?, ?, ?, ?)', [
        blob.hash,
        blob.blockId,
        blob.size,
        blob.mime,
        blob.name,
        blob.available ? 1 : 0,
      ]);
    }
    for (final segment in snapshot.segments) {
      _db.execute('INSERT INTO segments (stream_id, segment_id, first_seq, last_seq, file_hash, sealed, covered_bytes) VALUES (?, ?, ?, ?, ?, ?, ?)', [
        segment.streamId,
        segment.segmentId,
        segment.firstSeq,
        segment.lastSeq,
        segment.fileHash,
        segment.sealed ? 1 : 0,
        segment.coveredBytes,
      ]);
    }
    for (final placement in snapshot.viewPlacements) {
      _db.execute('INSERT INTO view_placements (view_id, block_id, data_json) VALUES (?, ?, ?)', [placement.viewId, placement.blockId, placement.dataJson]);
    }
    _setMeta('indexed_at_ms', '${DateTime.now().millisecondsSinceEpoch}');
    _setMeta('schema_snapshot', snapshot.schemaSnapshotJson);
  }

  /// Replaces the cached remote verification positions in one transaction.
  void savePositions(List<IndexStreamPosition> positions) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      _replacePositions(positions);
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  void _replacePositions(List<IndexStreamPosition> positions) {
    _db.execute('DELETE FROM streams');
    for (final position in positions) {
      _db.execute('INSERT INTO streams (stream_id, last_verified_seq, segment_id, first_seq, content_hash, covered_bytes, is_active, suspended) VALUES (?, ?, ?, ?, ?, ?, ?, ?)', [
        position.streamId,
        position.lastVerifiedSeq,
        position.segmentId,
        position.firstSeq,
        position.contentHash,
        position.coveredBytes,
        position.isActive ? 1 : 0,
        position.suspended ? 1 : 0,
      ]);
    }
  }

  List<IndexStreamPosition> positions() {
    return [
      for (final row in _db.select('SELECT * FROM streams ORDER BY stream_id ASC'))
        IndexStreamPosition(
          streamId: row['stream_id'] as String,
          lastVerifiedSeq: row['last_verified_seq'] as int,
          segmentId: row['segment_id'] as String,
          firstSeq: row['first_seq'] as int,
          contentHash: row['content_hash'] as String,
          coveredBytes: row['covered_bytes'] as int,
          isActive: (row['is_active'] as int) == 1,
          suspended: (row['suspended'] as int) == 1,
        ),
    ];
  }

  /// Total block rows, including retired and identity-conflicted blocks.
  int get blockCount => _db.select('SELECT COUNT(*) AS c FROM blocks').first['c'] as int;

  // --------------------------------------------------------------- queries

  /// Blocks referencing [targetId] by ID — backlinks. The occurrence leads
  /// to the target's home block; the source block is where the reference
  /// renders (decisions-rationale.md §Block-centric vault and stable identities). Retired and identity-conflicted sources are excluded:
  /// they are not part of the displayed tree.
  List<Backlink> backlinks(String targetId) {
    return [
      for (final row in _db.select(
        'SELECT r.source_block AS source, r.kind AS kind, b.page_id AS page, b.type AS type FROM block_references r '
        'JOIN blocks b ON b.block_id = r.source_block '
        'WHERE r.target = ? AND b.retired = 0 AND b.identity_conflicted = 0 ORDER BY r.source_block, r.ordinal',
        [targetId],
      ))
        Backlink(sourceBlockId: row['source'] as String, sourcePageId: row['page'] as String?, sourceType: row['type'] as String, kind: row['kind'] as String),
    ];
  }

  /// Full-text search over displayed block content: a case-sensitive LIKE
  /// substring — the only predicate, so sub-token substrings ('ell' vs
  /// 'hello') and Unicode text behave identically on every platform. The
  /// FTS5 table is not queried (see the library comment).
  List<SearchHit> search(String text, {int limit = 100}) {
    if (text.trim().isEmpty) {
      return const [];
    }
    return [
      for (final row in _db.select(
        'SELECT b.block_id AS id, b.page_id AS page, b.type AS type FROM block_text t JOIN blocks b ON b.block_id = t.block_id '
        "WHERE t.text LIKE '%' || ? || '%' ESCAPE '\\' AND b.retired = 0 AND b.identity_conflicted = 0 LIMIT ?",
        [_escapeLike(text), limit],
      ))
        SearchHit(blockId: row['id'] as String, pageId: row['page'] as String?, type: row['type'] as String),
    ];
  }

  /// A computed block query (query-block semantics): type filter, typed
  /// property equality filters, free-text filter. Computed on every call —
  /// results are never materialized into the tree.
  List<BlockQueryHit> queryBlocks(BlockQuery query) {
    final clauses = <String>['b.retired = 0', 'b.identity_conflicted = 0'];
    final params = <Object?>[];
    if (query.type != null) {
      clauses.add('b.type = ?');
      params.add(query.type);
    }
    for (final entry in query.props.entries) {
      clauses.add('EXISTS (SELECT 1 FROM properties pr WHERE pr.block_id = b.block_id AND pr.key = ? AND pr.deleted = 0 AND pr.conflicted = 0 AND pr.value_json = ?)');
      params.add(entry.key);
      params.add(_encodeJson(entry.value));
    }
    if (query.text != null && query.text!.trim().isNotEmpty) {
      // Case-sensitive LIKE substring — the same predicate search() uses.
      clauses.add("EXISTS (SELECT 1 FROM block_text bt WHERE bt.block_id = b.block_id AND bt.text LIKE '%' || ? || '%' ESCAPE '\\')");
      params.add(_escapeLike(query.text!));
    }
    return [
      for (final row in _db.select('SELECT b.block_id AS id, b.page_id AS page, b.type AS type FROM blocks b WHERE ${clauses.join(' AND ')} ORDER BY b.block_id LIMIT ?', [
        ...params,
        query.limit,
      ]))
        BlockQueryHit(blockId: row['id'] as String, pageId: row['page'] as String?, type: row['type'] as String),
    ];
  }

  /// Calendar entries: live blocks carrying an explicit date property in
  /// the inclusive [from]–[to] range (`yyyy-mm-dd`).
  List<CalendarEntry> calendarEntries({required String from, required String to, int limit = 500}) {
    return [
      for (final row in _db.select(
        'SELECT pr.block_id AS id, pr.key AS key, pr.value_date AS date, b.page_id AS page, b.type AS type FROM properties pr '
        'JOIN blocks b ON b.block_id = pr.block_id '
        'WHERE pr.value_date IS NOT NULL AND pr.value_date >= ? AND pr.value_date <= ? AND pr.deleted = 0 AND pr.conflicted = 0 '
        'AND b.retired = 0 AND b.identity_conflicted = 0 ORDER BY pr.value_date, pr.block_id LIMIT ?',
        [from, to, limit],
      ))
        CalendarEntry(blockId: row['id'] as String, pageId: row['page'] as String?, type: row['type'] as String, propKey: row['key'] as String, date: row['date'] as String),
    ];
  }

  /// Resolves the occurrences of a ref/query block to their HOME blocks.
  /// A `query` block computes its spec from the index on every call; a ref
  /// occurrence resolves to the referenced block itself. Nothing is written
  /// back into the tree (decisions-rationale.md §Block-centric vault and stable identities).
  List<Occurrence> occurrencesOf(String blockId) {
    final block = _blockRow(blockId);
    if (block == null) {
      return const [];
    }
    final seen = <String>{};
    final result = <Occurrence>[];

    void addHome(String homeId) {
      if (!seen.add(homeId)) {
        return;
      }
      final home = _blockRow(homeId);
      if (home == null || (home['retired'] as int) == 1 || (home['identity_conflicted'] as int) == 1) {
        return;
      }
      result.add(Occurrence(homeBlockId: homeId, homePageId: home['page_id'] as String?, homeType: home['type'] as String));
    }

    if (block['type'] == 'query') {
      final spec = _querySpec(blockId);
      if (spec != null) {
        for (final hit in queryBlocks(spec)) {
          addHome(hit.blockId);
        }
      }
    }
    for (final row in _db.select('SELECT target FROM block_references WHERE source_block = ? ORDER BY ordinal', [blockId])) {
      addHome(row['target'] as String);
    }
    return result;
  }

  /// The persisted query spec of a `query` block: its `query` property,
  /// decoded into a [BlockQuery]. A missing property, malformed JSON, or
  /// wrongly typed members yield null (the block simply matches nothing) —
  /// a bad spec can never crash the worker.
  BlockQuery? _querySpec(String blockId) {
    final rows = _db.select("SELECT value_json FROM properties WHERE block_id = ? AND key = 'query' AND deleted = 0 AND conflicted = 0", [blockId]);
    if (rows.isEmpty) {
      return null;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rows.first['value_json'] as String);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) {
      return null;
    }
    final type = decoded['type'];
    final text = decoded['text'];
    final props = decoded['props'];
    // Members that ARE present must have the right type; absent members
    // stay absent (a legitimate minimal spec), wrongly typed members make
    // the whole spec unusable (the block matches nothing).
    if ((decoded.containsKey('type') && type is! String) || (decoded.containsKey('text') && text is! String) || (decoded.containsKey('props') && props is! Map)) {
      return null;
    }
    return BlockQuery(
      type: type is String ? type : null,
      props: props is Map<String, Object?> ? props : (props is Map ? Map<String, Object?>.from(props) : const {}),
      text: text is String ? text : null,
    );
  }

  Map<String, Object?>? _blockRow(String blockId) {
    final rows = _db.select('SELECT * FROM blocks WHERE block_id = ?', [blockId]);
    return rows.isEmpty ? null : rows.first;
  }

  // ----------------------------------------------------------------- utils

  void _setMeta(String key, String value) {
    _db.execute('INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value', [key, value]);
  }

  /// The `value_date` projection for the calendar column: only explicit
  /// date-typed keys ([calendarDatePropertyKeys]) with a real date value
  /// produce a date (see [calendarDateOfProperty]).
  static String? normalizeDateColumn(String key, Object? value) => calendarDateOfProperty(key, value);

  static String _valueKind(Object? value) => switch (value) {
    null => 'null',
    bool _ => 'bool',
    num _ => 'num',
    String _ => 'string',
    _ => 'json',
  };

  static String _encodeJson(Object? value) => utf8.decode(canonicalJson.encode(value));

  static String _escapeLike(String value) => value.replaceAll('\\', '\\\\').replaceAll('%', '\\%').replaceAll('_', '\\_');

  /// Checkpoints the WAL and closes the database.
  void close() {
    try {
      _db.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    } on Object {
      // Closing must never throw because a checkpoint failed.
    }
    _db.close();
  }

  void _rollback() {
    try {
      _db.execute('ROLLBACK');
    } on Object {
      // Nothing sensible left to do; the next open discards on failure.
    }
  }
}
