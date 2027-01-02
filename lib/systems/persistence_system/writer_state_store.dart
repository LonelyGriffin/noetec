// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Irreplaceable device-local state in `.noetec/state.sqlite`: stream identity,
// own head, active segment, publication outbox and unsaved-branch WAL. Private
// keys remain in secure storage; this database is never synchronized.
//
// Outbox insertion and own-head advancement are atomic. Recovery resumes the
// recorded publication stages. Missing state cannot continue the old stream:
// recovery requires a new device ID and a new stream. SQLite calls are synchronous
// on the caller isolate; an async worker boundary is separate platform hardening.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/sqlite_schema_validation.dart';
import 'package:noetec/systems/persistence_system/branch_wal_codec.dart';
import 'package:noetec/systems/persistence_system/branch_wal_record.dart';
import 'package:noetec/systems/sync_system/blob_publication.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

class WriterStateException implements Exception {
  WriterStateException(this.message);

  final String message;

  @override
  String toString() => 'WriterStateException: $message';
}

/// No writer-state database exists at the requested path. The caller must go
/// through the explicit [WriterStateStore.create] flow, which is where a fresh
/// deviceId is supplied after a loss — the old stream can never be continued
/// implicitly.
class WriterStateMissingException extends WriterStateException {
  WriterStateMissingException(super.message);
}

/// A file exists at the writer-state path but cannot be used as writer state:
/// it is not a SQLite database, carries no writer-state schema, or is missing
/// required tables. Distinct from [WriterStateMissingException] so the caller
/// can route both to the same recovery (a new deviceId and a new stream, §10)
/// while never mistaking garbage for a usable stream position.
class WriterStateUnusableException extends WriterStateException {
  WriterStateUnusableException(super.message);
}

/// A retry collided with a different durable record for the same sequence:
/// the same seq was published with different exact bytes or a different
/// affected set. This is a fork attempt and stops publication instead of
/// silently reusing the number.
class WriterStateForkException extends WriterStateException {
  WriterStateForkException(super.message);
}

/// Recovery stage of one outboxed publication (openspec/reference/sync-transactions.md §12).
/// `recorded` is the initial durable state; `complete` removes the outbox row.
enum PublicationStage {
  recorded('recorded'),
  journalPublished('journalPublished'),
  mergeApplied('mergeApplied');

  const PublicationStage(this.wireName);

  final String wireName;
}

/// One durable outbox record: the exact transaction bytes to republish after
/// a partial write (§9.1) plus the affected set, the recovery stage, and the
/// durable blob sources needed before journal publication. [requiredBlobs] is
/// empty when the transaction requires no blobs.
final class PendingPublication {
  PendingPublication({
    required this.seq,
    required Uint8List txBytes,
    required List<String> affectedBlockIds,
    required this.stage,
    required this.updatedAtMs,
    required List<RequiredBlob> requiredBlobs,
  }) : txBytes = Uint8List.fromList(txBytes),
       affectedBlockIds = List.unmodifiable(affectedBlockIds),
       requiredBlobs = List.unmodifiable(requiredBlobs);

  final int seq;
  final Uint8List txBytes;
  final List<String> affectedBlockIds;
  final PublicationStage stage;
  final int updatedAtMs;
  final List<RequiredBlob> requiredBlobs;
}

/// Exact bytes and affected set retained for active-segment reconstruction
/// until rotation.
final class ActiveSegmentEntry {
  ActiveSegmentEntry({required this.seq, required Uint8List txBytes, required List<String> affectedBlockIds})
    : txBytes = Uint8List.fromList(txBytes),
      affectedBlockIds = List.unmodifiable(affectedBlockIds);

  final int seq;
  final Uint8List txBytes;
  final List<String> affectedBlockIds;
}

/// The device identity stored in writer state. There are no private keys
/// here — only the public identity pair.
final class WriterIdentity {
  const WriterIdentity({required this.deviceId, required this.userId, required this.createdAtMs});

  final String deviceId;
  final String userId;
  final int createdAtMs;
}

/// The own stream's durable head: last sequence, the active-segment content
/// identity, and the metadata needed to reseal after a partial write.
final class OwnStreamHead {
  const OwnStreamHead({required this.lastSeq, required this.activeSegmentId, required this.activeFirstSeq, required this.activeContentHash, required this.activeCoveredBytes});

  /// The last durably recorded own sequence; the next transaction uses
  /// `lastSeq + 1`. Zero means no transaction has been recorded yet.
  final int lastSeq;

  final String activeSegmentId;
  final int activeFirstSeq;

  /// SHA-256 hex of `UTF8("noetec.segment\0") || exact covered prefix
  /// bytes` of the published active head — the durable CONTENT IDENTITY of
  /// the head (never a raw file digest). Null when the current segment has
  /// not published anything yet (e.g. right after a rotation).
  final String? activeContentHash;

  /// Exact bytes of the active segment content before its pending seal, used
  /// to reconstruct and reseal after a partial write (§9.1).
  final int activeCoveredBytes;
}

/// The outcome of loading durable unsaved branches: every branch that decoded
/// successfully plus one structured failure per corrupted branch, so one bad
/// record never blocks recovery of the rest.
final class BranchLoadResult {
  BranchLoadResult({required List<BranchWalRecord> records, required List<BranchLoadFailure> failures})
    : records = List.unmodifiable(records),
      failures = List.unmodifiable(failures);

  final List<BranchWalRecord> records;

  /// Decoding failures keyed by branch, ordered by branch ID like [records].
  final List<BranchLoadFailure> failures;

  bool get hasFailures => failures.isNotEmpty;
}

/// One branch that failed to decode from the durable WAL. The branch's rows
/// are left untouched for the caller to preserve or drop explicitly.
final class BranchLoadFailure {
  const BranchLoadFailure({required this.branchId, required this.error, required this.stackTrace});

  final String branchId;
  final Object error;
  final StackTrace stackTrace;

  @override
  String toString() => 'BranchLoadFailure($branchId): $error';
}

final class WriterStateStore {
  WriterStateStore._(this._db, this.path);

  static final Logger _log = Logger('WriterStateStore');

  /// Fixed marker for the mutable pre-RC development schema. The complete
  /// structure, not this integer alone, determines whether writer state opens.
  static const int developmentSchemaMarker = 0;

  static const Map<String, String> _tableDefinitions = {
    'meta': '''
      CREATE TABLE IF NOT EXISTS meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''',
    'own_stream': '''
      CREATE TABLE IF NOT EXISTS own_stream (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        last_seq INTEGER NOT NULL CHECK (last_seq >= 0),
        active_segment_id TEXT NOT NULL,
        active_first_seq INTEGER NOT NULL,
        active_content_hash TEXT,
        active_covered_bytes INTEGER NOT NULL DEFAULT 0
      )
    ''',
    'outbox': '''
      CREATE TABLE IF NOT EXISTS outbox (
        seq INTEGER PRIMARY KEY CHECK (seq >= 1),
        tx_bytes BLOB NOT NULL,
        affected_set TEXT NOT NULL,
        stage TEXT NOT NULL CHECK (stage IN ('recorded', 'journalPublished', 'mergeApplied')),
        updated_at_ms INTEGER NOT NULL,
        required_blobs TEXT NOT NULL
      )
    ''',
    'active_entries': '''
      CREATE TABLE IF NOT EXISTS active_entries (
        seq INTEGER PRIMARY KEY CHECK (seq >= 1),
        tx_bytes BLOB NOT NULL,
        affected_set TEXT NOT NULL
      )
    ''',
    'branches': '''
      CREATE TABLE IF NOT EXISTS branches (
        branch_id TEXT PRIMARY KEY,
        updated_at_ms INTEGER NOT NULL
      )
    ''',
    'branch_base': '''
      CREATE TABLE IF NOT EXISTS branch_base (
        branch_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        block_id TEXT NOT NULL,
        payload BLOB NOT NULL,
        PRIMARY KEY (branch_id, position)
      )
    ''',
    'branch_current': '''
      CREATE TABLE IF NOT EXISTS branch_current (
        branch_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        block_id TEXT NOT NULL,
        payload BLOB NOT NULL,
        PRIMARY KEY (branch_id, position)
      )
    ''',
    'branch_created': '''
      CREATE TABLE IF NOT EXISTS branch_created (
        branch_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        block_id TEXT NOT NULL,
        PRIMARY KEY (branch_id, position)
      )
    ''',
    'branch_deletes': '''
      CREATE TABLE IF NOT EXISTS branch_deletes (
        branch_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        block_id TEXT NOT NULL,
        payload BLOB NOT NULL,
        PRIMARY KEY (branch_id, position)
      )
    ''',
  };

  static const BranchWalCodec _branchCodec = BranchWalCodec();

  final Database _db;

  /// Absolute path of the underlying `.noetec/state.sqlite` file.
  final String path;

  /// The writer-state file for a vault root, always under `.noetec`.
  static String stateFilePathFor(String vaultRoot) => p.join(vaultRoot, '.noetec', 'state.sqlite');

  static void _assertLocalPath(String stateFilePath) {
    final segments = p.split(p.normalize(stateFilePath));
    if (segments.contains('.sync')) {
      throw ArgumentError.value(stateFilePath, 'stateFilePath', 'writer state is irreplaceable local state and must never live inside .sync');
    }
  }

  /// Opens existing writer state or throws a typed recovery error. Failed
  /// opens close the database; unexpected errors propagate.
  static WriterStateStore open(String stateFilePath) {
    _assertLocalPath(stateFilePath);
    if (!File(stateFilePath).existsSync()) {
      throw WriterStateMissingException('no writer-state database at $stateFilePath');
    }
    final db = sqlite3.open(stateFilePath);
    try {
      _configurePragmas(db);
      _checkSchema(db);
      return WriterStateStore._(db, stateFilePath);
    } on SqliteException catch (error) {
      db.close();
      throw WriterStateUnusableException('file at $stateFilePath is not a usable SQLite database (${error.message}); treating writer state as lost');
    } on Object {
      db.close();
      rethrow;
    }
  }

  /// Creates state for a new [deviceId] and [activeSegmentId]. Refuses to
  /// overwrite an existing database.
  static WriterStateStore create({required String stateFilePath, required String deviceId, required String userId, required String activeSegmentId}) {
    _assertLocalPath(stateFilePath);
    _requireId(deviceId, 'deviceId');
    _requireId(userId, 'userId');
    _requireId(activeSegmentId, 'activeSegmentId');
    final file = File(stateFilePath);
    if (file.existsSync()) {
      throw StateError('refusing to create writer state over an existing database: $stateFilePath');
    }
    Directory(p.dirname(stateFilePath)).createSync(recursive: true);
    final db = sqlite3.open(stateFilePath);
    try {
      _configurePragmas(db);
      db.execute('PRAGMA user_version = $developmentSchemaMarker;');
      for (final statement in _tableDefinitions.values) {
        db.execute(statement);
      }
      final now = _nowMs();
      db.execute('INSERT INTO meta (key, value) VALUES (?, ?)', ['device_id', deviceId]);
      db.execute('INSERT INTO meta (key, value) VALUES (?, ?)', ['user_id', userId]);
      db.execute('INSERT INTO meta (key, value) VALUES (?, ?)', ['created_at_ms', '$now']);
      db.execute('INSERT INTO own_stream (id, last_seq, active_segment_id, active_first_seq) VALUES (1, 0, ?, 1)', [activeSegmentId]);
      return WriterStateStore._(db, stateFilePath);
    } on Object {
      db.close();
      // A half-created database must not look like durable writer state.
      if (file.existsSync()) {
        file.deleteSync();
      }
      rethrow;
    }
  }

  static void _configurePragmas(Database db) {
    db
      ..execute('PRAGMA busy_timeout = 5000;')
      ..execute('PRAGMA foreign_keys = ON;')
      ..execute('PRAGMA journal_mode = WAL;')
      // Irreplaceable state: every commit must survive an OS crash.
      ..execute('PRAGMA synchronous = FULL;');
  }

  /// Verifies the fixed development marker and complete current structure.
  /// Unsupported state is never discarded, recreated, migrated, or modified.
  static const Map<String, List<String>> _baseTableColumns = {
    'meta': ['key', 'value'],
    'own_stream': ['id', 'last_seq', 'active_segment_id', 'active_first_seq', 'active_content_hash', 'active_covered_bytes'],
    'outbox': ['seq', 'tx_bytes', 'affected_set', 'stage', 'updated_at_ms', 'required_blobs'],
    'active_entries': ['seq', 'tx_bytes', 'affected_set'],
    'branches': ['branch_id', 'updated_at_ms'],
    'branch_base': ['branch_id', 'position', 'block_id', 'payload'],
    'branch_current': ['branch_id', 'position', 'block_id', 'payload'],
    'branch_created': ['branch_id', 'position', 'block_id'],
    'branch_deletes': ['branch_id', 'position', 'block_id', 'payload'],
  };

  static void _checkSchema(Database db) {
    final marker = db.select('PRAGMA user_version;').first.columnAt(0) as int;
    if (marker != developmentSchemaMarker) {
      throw WriterStateUnusableException('writer-state development marker $marker is unsupported (expected $developmentSchemaMarker); the file is preserved for explicit recovery');
    }
    _validateSchemaShape(db);
  }

  static void _validateSchemaShape(Database db) {
    try {
      validateSqliteSchema(db, tables: {for (final entry in _baseTableColumns.entries) entry.key: (columns: entry.value, createSql: _tableDefinitions[entry.key]!)});
    } on FormatException catch (error) {
      throw WriterStateUnusableException('writer-state structure is invalid: $error; the file is preserved for explicit recovery');
    }

    final ownStream = db.select('SELECT * FROM own_stream');
    if (ownStream.length != 1 || ownStream.single['id'] != 1) {
      throw WriterStateUnusableException('writer-state database must contain exactly one own_stream identity row');
    }

    const requiredMeta = {'device_id', 'user_id', 'created_at_ms'};
    final values = <String, String>{};
    for (final row in db.select('SELECT key, value FROM meta')) {
      final key = row['key'];
      final value = row['value'];
      if (key is! String || value is! String) {
        throw WriterStateUnusableException('writer-state identity metadata has a non-text key or value');
      }
      values[key] = value;
    }
    if (values.length != requiredMeta.length ||
        !requiredMeta.every(values.containsKey) ||
        values['device_id']!.isEmpty ||
        values['user_id']!.isEmpty ||
        int.tryParse(values['created_at_ms']!) == null) {
      throw WriterStateUnusableException('writer-state identity metadata is incomplete or malformed');
    }
  }

  static int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  static void _requireId(String value, String what) {
    if (value.isEmpty) {
      throw ArgumentError.value(value, what, 'must not be empty');
    }
  }

  static T _read<T>(String what, T Function() read) {
    try {
      return read();
    } on WriterStateUnusableException {
      rethrow;
    } on Object catch (error) {
      if (error is SqliteException || error is TypeError || error is RangeError) {
        throw WriterStateUnusableException('failed to read $what from writer state: $error');
      }
      rethrow;
    }
  }

  WriterIdentity get identity {
    final values = <String, String>{for (final row in _read('meta', () => _db.select('SELECT key, value FROM meta'))) row['key'] as String: row['value'] as String};
    return WriterIdentity(
      deviceId: values['device_id'] ?? (throw WriterStateUnusableException('writer state is missing device_id')),
      userId: values['user_id'] ?? (throw WriterStateUnusableException('writer state is missing user_id')),
      createdAtMs: _parseMetaMillis(values['created_at_ms']),
    );
  }

  static int _parseMetaMillis(String? raw) {
    if (raw == null) {
      throw WriterStateUnusableException('writer state is missing created_at_ms');
    }
    final parsed = int.tryParse(raw);
    if (parsed == null) {
      throw WriterStateUnusableException('writer state has a malformed created_at_ms: "$raw"');
    }
    return parsed;
  }

  OwnStreamHead get ownHead {
    final row = _read('own_stream', () => _db.select('SELECT * FROM own_stream WHERE id = 1').first);
    return _read(
      'own_stream',
      () => OwnStreamHead(
        lastSeq: row['last_seq'] as int,
        activeSegmentId: row['active_segment_id'] as String,
        activeFirstSeq: row['active_first_seq'] as int,
        activeContentHash: row['active_content_hash'] as String?,
        activeCoveredBytes: row['active_covered_bytes'] as int,
      ),
    );
  }

  /// Atomically records [exactBytes], [affectedBlockIds] and the next own
  /// sequence. Identical retries are no-ops; different content for the same
  /// sequence is a fork.
  PendingPublication beginPublication({
    required SyncTransaction transaction,
    required List<int> exactBytes,
    required List<String> affectedBlockIds,
    List<RequiredBlob> requiredBlobs = const [],
  }) {
    if (exactBytes.isEmpty) {
      throw ArgumentError.value(exactBytes, 'exactBytes', 'must not be empty');
    }
    if (affectedBlockIds.isEmpty) {
      throw ArgumentError.value(affectedBlockIds, 'affectedBlockIds', 'the affected set of a save must not be empty');
    }
    for (final id in affectedBlockIds) {
      _requireId(id, 'affected block ID');
    }
    final identity = this.identity;
    if (transaction.streamId.canonical != '${identity.userId}--${identity.deviceId}') {
      throw WriterStateException('transaction stream ${transaction.streamId.canonical} does not belong to this writer identity');
    }

    final affectedJson = utf8.decode(canonicalJson.encode([...affectedBlockIds]..sort()));
    final blobsJson = _encodeRequiredBlobs(requiredBlobs);
    _db.execute('BEGIN IMMEDIATE');
    try {
      final existingRow = _selectOutboxRow(transaction.seq);
      if (existingRow != null) {
        final existingBytes = existingRow['tx_bytes'] as Uint8List;
        if (!_bytesEqual(existingBytes, exactBytes)) {
          throw WriterStateForkException('seq ${transaction.seq} already has durable outbox bytes that differ; refusing to reuse the sequence number');
        }
        if (existingRow['affected_set'] as String != affectedJson) {
          throw WriterStateForkException(
            'seq ${transaction.seq} already has a different durable affected set; the retry would skip derived-state updates for blocks the original save covered',
          );
        }
        final existing = _publicationFromRow(existingRow);
        if (_encodeRequiredBlobs(existing.requiredBlobs) != blobsJson) {
          throw WriterStateForkException('seq ${transaction.seq} already has different durable required blob sources; refusing to reuse the sequence number');
        }
        _checkActiveEntryRetry(transaction.seq, exactBytes, affectedJson);
        _db.execute('COMMIT');
        return existing;
      }
      final lastSeq = ownHead.lastSeq;
      if (transaction.seq != lastSeq + 1) {
        throw WriterStateException('seq ${transaction.seq} does not follow the last durable seq $lastSeq; seq cannot skip ahead without a durable outbox record');
      }
      _db.execute('INSERT INTO outbox (seq, tx_bytes, affected_set, stage, updated_at_ms, required_blobs) VALUES (?, ?, ?, ?, ?, ?)', [
        transaction.seq,
        Uint8List.fromList(exactBytes),
        affectedJson,
        PublicationStage.recorded.wireName,
        _nowMs(),
        blobsJson,
      ]);
      // The exact bytes also enter the active-segment reconstruction set in
      // the same SQL transaction: a sequence advance, its outbox record, and
      // its active entry are one atomic durable unit.
      _db.execute('INSERT INTO active_entries (seq, tx_bytes, affected_set) VALUES (?, ?, ?)', [transaction.seq, Uint8List.fromList(exactBytes), affectedJson]);
      _db.execute('UPDATE own_stream SET last_seq = ? WHERE id = 1', [transaction.seq]);
      _db.execute('COMMIT');
      return PendingPublication(
        seq: transaction.seq,
        txBytes: Uint8List.fromList(exactBytes),
        affectedBlockIds: [...affectedBlockIds]..sort(),
        stage: PublicationStage.recorded,
        updatedAtMs: _nowMs(),
        requiredBlobs: requiredBlobs,
      );
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// Marks journal publication and optionally records the new head identity.
  /// Identical retries are no-ops; a contradictory current head is a fork.
  void markJournalPublished(int seq, {String? headContentHash, int? coveredBytes}) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final row = _requireOutboxRow(seq);
      final current = _stageFromWire(row['stage'] as String);
      if (current == PublicationStage.journalPublished) {
        _checkJournalRepeat(seq, headContentHash, coveredBytes);
        _db.execute('COMMIT');
        return;
      }
      _requireStrictStep(current, PublicationStage.journalPublished, seq);
      _requireEarlierCaughtUp(seq, PublicationStage.journalPublished);
      if (headContentHash != null || coveredBytes != null) {
        _db.execute('UPDATE own_stream SET active_content_hash = COALESCE(?, active_content_hash), active_covered_bytes = COALESCE(?, active_covered_bytes) WHERE id = 1', [
          headContentHash,
          coveredBytes,
        ]);
      }
      _setStage(seq, PublicationStage.journalPublished);
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// Marks the merge/index application step (§12 step 4) as done. Idempotent.
  void markMergeApplied(int seq) => _advanceOneStep(seq, PublicationStage.mergeApplied);

  /// Removes a fully projected publication from the outbox. Earlier stages,
  /// out-of-order sequences and unknown sequences are rejected; repeats of a
  /// completed sequence are no-ops.
  void markComplete(int seq) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final row = _selectOutboxRow(seq);
      if (row == null) {
        if (seq <= ownHead.lastSeq) {
          // The seq was recorded and its outbox row is gone: it completed
          // earlier. Completion is idempotent.
          _db.execute('COMMIT');
          return;
        }
        throw WriterStateException('no pending publication for seq $seq (last durable seq is ${ownHead.lastSeq})');
      }
      final stage = _stageFromWire(row['stage'] as String);
      if (stage != PublicationStage.mergeApplied) {
        throw WriterStateException('publication seq $seq is at stage ${stage.wireName}; it cannot complete before mergeApplied');
      }
      final earlierPending = _db.select('SELECT COUNT(*) AS count FROM outbox WHERE seq < ?', [seq]).first['count'] as int;
      if (earlierPending > 0) {
        throw WriterStateException('publication seq $seq cannot complete while $earlierPending earlier publication(s) are still pending; publications complete in seq order');
      }
      _db.execute('DELETE FROM outbox WHERE seq = ?', [seq]);
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// All publications that are not yet fully completed, ordered by seq — the
  /// recovery set read after a restart (§12, §9.1).
  List<PendingPublication> pendingPublications() {
    return _read('outbox', () => [for (final row in _db.select('SELECT * FROM outbox ORDER BY seq ASC')) _publicationFromRow(row)]);
  }

  /// The exact recorded bytes and affected sets of every transaction in the
  /// current active segment, ordered by seq — the input for
  /// SegmentOwnerWriter.reconstruct after a partial active-file write (§9.1).
  /// Entries survive their publication's completion (completion clears only
  /// the outbox) and are removed when the active segment rotates.
  List<ActiveSegmentEntry> activeSegmentEntries() {
    return _read(
      'active_entries',
      () => [
        for (final row in _db.select('SELECT seq, tx_bytes, affected_set FROM active_entries ORDER BY seq ASC'))
          ActiveSegmentEntry(seq: row['seq'] as int, txBytes: row['tx_bytes'] as Uint8List, affectedBlockIds: _affectedFromJson(row['affected_set'] as String)),
      ],
    );
  }

  /// Replaces the WAL of one unsaved editing branch atomically. The record
  /// carries the original base versions, the current editor state,
  /// deletedProps, staged deletes, and every created block ID, so replay after
  /// a restart is deterministic (decisions-rationale.md §Local writer state and rebuildable index, openspec/reference/sync-transactions.md §12).
  void saveBranch(BranchWalRecord record) {
    _requireId(record.branchId, 'branchId');
    final basePayloads = [for (final base in record.base) _branchCodec.encodeBaseBlock(base)];
    final currentPayloads = [for (final state in record.current) _branchCodec.encodeCurrentBlock(state)];
    final deletePayloads = [for (final delete in record.deletes) _branchCodec.encodeDelete(delete)];
    final createdIds = _branchCodec.encodeCreatedBlockIds(record.createdBlockIds);

    _db.execute('BEGIN IMMEDIATE');
    try {
      _deleteBranchRows(record.branchId);
      _db.execute('INSERT INTO branches (branch_id, updated_at_ms) VALUES (?, ?)', [record.branchId, _nowMs()]);
      for (var i = 0; i < record.base.length; i++) {
        _db.execute('INSERT INTO branch_base (branch_id, position, block_id, payload) VALUES (?, ?, ?, ?)', [record.branchId, i, record.base[i].blockId, basePayloads[i]]);
      }
      for (var i = 0; i < record.current.length; i++) {
        _db.execute('INSERT INTO branch_current (branch_id, position, block_id, payload) VALUES (?, ?, ?, ?)', [record.branchId, i, record.current[i].blockId, currentPayloads[i]]);
      }
      for (var i = 0; i < createdIds.length; i++) {
        _db.execute('INSERT INTO branch_created (branch_id, position, block_id) VALUES (?, ?, ?)', [record.branchId, i, createdIds[i]]);
      }
      for (var i = 0; i < record.deletes.length; i++) {
        _db.execute('INSERT INTO branch_deletes (branch_id, position, block_id, payload) VALUES (?, ?, ?, ?)', [record.branchId, i, record.deletes[i].blockId, deletePayloads[i]]);
      }
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// Loads all durable unsaved branches, ordered by branch ID for
  /// determinism. One corrupted branch never blocks the others: its failure
  /// is reported in [BranchLoadResult.failures] with its branch ID, and the
  /// caller decides how to preserve or drop it — the store does not delete
  /// data it could not decode.
  BranchLoadResult loadBranches() {
    final branchIds = _read('branches', () => [for (final row in _db.select('SELECT branch_id FROM branches ORDER BY branch_id ASC')) row['branch_id'] as String]);
    final records = <BranchWalRecord>[];
    final failures = <BranchLoadFailure>[];
    for (final branchId in branchIds) {
      try {
        records.add(_loadBranch(branchId));
      } on Object catch (error, stackTrace) {
        failures.add(BranchLoadFailure(branchId: branchId, error: error, stackTrace: stackTrace));
      }
    }
    return BranchLoadResult(records: records, failures: failures);
  }

  /// Drops one branch's durable WAL after its save completed.
  void deleteBranch(String branchId) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      _deleteBranchRows(branchId);
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// Starts a new active [segmentId] only after every publication reached the
  /// journal. Drops the old reconstruction entries and head identity.
  void updateActiveSegment({required String segmentId, required int firstSeq, int coveredBytes = 0}) {
    _requireId(segmentId, 'segmentId');
    if (firstSeq < 1) {
      throw ArgumentError.value(firstSeq, 'firstSeq', 'must be a positive integer');
    }
    _db.execute('BEGIN IMMEDIATE');
    try {
      final unpublished = _db.select('SELECT seq, stage FROM outbox ORDER BY seq ASC');
      for (final row in unpublished) {
        final stage = _stageFromWire(row['stage'] as String);
        if (stage.index < PublicationStage.journalPublished.index) {
          throw WriterStateException(
            'cannot rotate the active segment while seq ${row['seq']} has not reached the journal (at ${stage.wireName}); recovery would republish old bytes into the new segment context',
          );
        }
      }
      _db.execute('UPDATE own_stream SET active_segment_id = ?, active_first_seq = ?, active_content_hash = NULL, active_covered_bytes = ? WHERE id = 1', [
        segmentId,
        firstSeq,
        coveredBytes,
      ]);
      // The rotated segment is sealed and immutable; its exact bytes are no
      // longer needed for active-segment reconstruction.
      _db.execute('DELETE FROM active_entries');
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  /// Checkpoints the WAL and closes the database.
  void close() {
    try {
      _db.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    } on Object catch (error) {
      _log.warning('writer-state WAL checkpoint failed for $path', error);
    }
    _db.close();
  }

  BranchWalRecord _loadBranch(String branchId) {
    List<Map<String, Object?>> rows(String table) => _db.select('SELECT * FROM $table WHERE branch_id = ? ORDER BY position ASC', [branchId]).toList();
    return BranchWalRecord(
      branchId: branchId,
      base: [for (final row in rows('branch_base')) _branchCodec.decodeBaseBlock(row['payload'] as Uint8List)],
      current: [for (final row in rows('branch_current')) _branchCodec.decodeCurrentBlock(row['payload'] as Uint8List)],
      createdBlockIds: {for (final row in rows('branch_created')) row['block_id'] as String},
      deletes: [for (final row in rows('branch_deletes')) _branchCodec.decodeDelete(row['payload'] as Uint8List)],
    );
  }

  void _deleteBranchRows(String branchId) {
    for (final table in const ['branch_base', 'branch_current', 'branch_created', 'branch_deletes', 'branches']) {
      _db.execute('DELETE FROM $table WHERE branch_id = ?', [branchId]);
    }
  }

  Map<String, Object?>? _selectOutboxRow(int seq) {
    final rows = _db.select('SELECT * FROM outbox WHERE seq = ?', [seq]);
    return rows.isEmpty ? null : rows.first;
  }

  Map<String, Object?> _requireOutboxRow(int seq) {
    final row = _selectOutboxRow(seq);
    if (row == null) {
      throw WriterStateException('no pending publication for seq $seq');
    }
    return row;
  }

  /// Advances [seq] to [target] exactly one stage, or does nothing when the
  /// record is already at [target]. Publication stages form a strict chain:
  /// skipping a stage or moving backwards is rejected, so a save can never
  /// report success without every intermediate step (§12).
  void _advanceOneStep(int seq, PublicationStage target) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final row = _requireOutboxRow(seq);
      final current = _stageFromWire(row['stage'] as String);
      if (current != target) {
        _requireStrictStep(current, target, seq);
        _requireEarlierCaughtUp(seq, target);
        _setStage(seq, target);
      }
      // current == target: idempotent repeat, nothing to do.
      _db.execute('COMMIT');
    } on Object {
      _rollback();
      rethrow;
    }
  }

  static void _requireStrictStep(PublicationStage current, PublicationStage target, int seq) {
    if (current.index != target.index - 1) {
      throw WriterStateException('publication seq $seq is at stage ${current.wireName}; it cannot move to ${target.wireName} — stages advance exactly one step (§12)');
    }
  }

  /// Cross-seq ordering: seq N may reach [target] only when every pending
  /// seq < N has already reached it. Recovery replays pending publications in
  /// seq order; a later save must never outrun an earlier one.
  void _requireEarlierCaughtUp(int seq, PublicationStage target) {
    final earlier = _db.select('SELECT seq, stage FROM outbox WHERE seq < ? ORDER BY seq ASC', [seq]);
    for (final row in earlier) {
      final otherStage = _stageFromWire(row['stage'] as String);
      if (otherStage.index < target.index) {
        throw WriterStateException('publication seq $seq cannot reach ${target.wireName} while earlier seq ${row['seq']} is still at ${otherStage.wireName}');
      }
    }
  }

  /// On an idempotent repeat of journalPublished for the current own head,
  /// the head parameters must match the stored head exactly; a different head
  /// for an already published seq is a fork. Repeats without parameters, and
  /// repeats for older seqs (whose head belongs to a later publication), stay
  /// no-ops.
  void _checkJournalRepeat(int seq, String? headContentHash, int? coveredBytes) {
    if (headContentHash == null && coveredBytes == null) {
      return;
    }
    if (seq != ownHead.lastSeq) {
      return;
    }
    final head = ownHead;
    // A stored null content identity / zero covered bytes means the first
    // call did not record them; providing them now really fills the record
    // in. Only a value that contradicts the stored head is a fork.
    final headMismatch = headContentHash != null && head.activeContentHash != null && headContentHash != head.activeContentHash;
    final bytesMismatch = coveredBytes != null && head.activeCoveredBytes != 0 && coveredBytes != head.activeCoveredBytes;
    if (headMismatch || bytesMismatch) {
      throw WriterStateForkException('seq $seq is already journalPublished with a different head content identity; refusing to rewrite the published head (fork)');
    }
    final fillHead = headContentHash != null && head.activeContentHash == null;
    final fillBytes = coveredBytes != null && head.activeCoveredBytes == 0;
    if (fillHead || fillBytes) {
      _db.execute(
        'UPDATE own_stream SET active_content_hash = COALESCE(active_content_hash, ?), active_covered_bytes = CASE WHEN active_covered_bytes = 0 THEN COALESCE(?, 0) ELSE active_covered_bytes END WHERE id = 1',
        [headContentHash, coveredBytes],
      );
    }
  }

  /// On an idempotent retry the active entry must carry the same exact bytes
  /// and affected set as the outbox record; any divergence is either a fork
  /// (different content) or corruption (missing entry).
  void _checkActiveEntryRetry(int seq, List<int> exactBytes, String affectedJson) {
    final rows = _db.select('SELECT tx_bytes, affected_set FROM active_entries WHERE seq = ?', [seq]);
    if (rows.isEmpty) {
      throw WriterStateUnusableException('active entry for seq $seq is missing although its publication is durably recorded; writer state is internally inconsistent');
    }
    final row = rows.first;
    if (!_bytesEqual(row['tx_bytes'] as Uint8List, exactBytes) || row['affected_set'] as String != affectedJson) {
      throw WriterStateForkException('active entry for seq $seq differs from the durable outbox record; refusing to reuse the sequence number');
    }
  }

  void _setStage(int seq, PublicationStage stage) {
    _db.execute('UPDATE outbox SET stage = ?, updated_at_ms = ? WHERE seq = ?', [stage.wireName, _nowMs(), seq]);
  }

  PendingPublication _publicationFromRow(Map<String, Object?> row) {
    final rawBlobs = row['required_blobs'];
    if (rawBlobs is! String) {
      throw WriterStateUnusableException('writer-state outbox seq ${row['seq']} has missing or non-string required_blobs; writer state is corrupt');
    }
    return PendingPublication(
      seq: row['seq'] as int,
      txBytes: row['tx_bytes'] as Uint8List,
      affectedBlockIds: _affectedFromJson(row['affected_set'] as String),
      stage: _stageFromWire(row['stage'] as String),
      updatedAtMs: row['updated_at_ms'] as int,
      requiredBlobs: _requiredBlobsFromJson(rawBlobs),
    );
  }

  static String _encodeRequiredBlobs(List<RequiredBlob> blobs) {
    final byIdentity = <String, RequiredBlob>{for (final blob in blobs) blob.identityKey: blob};
    final keys = byIdentity.keys.toList()..sort();
    return utf8.decode(
      canonicalJson.encode([
        for (final key in keys) {'reference': byIdentity[key]!.reference.toJson(), 'sourcePath': byIdentity[key]!.sourcePath},
      ]),
    );
  }

  static List<RequiredBlob> _requiredBlobsFromJson(String json) {
    try {
      final decoded = canonicalJson.decode(utf8.encode(json)) as List<Object?>;
      return [for (final entry in decoded) _requiredBlobFromEntry(entry)];
    } on Object catch (error) {
      throw WriterStateUnusableException('writer-state outbox has malformed required_blobs: $error');
    }
  }

  static RequiredBlob _requiredBlobFromEntry(Object? entry) {
    final map = (entry as Map).cast<String, Object?>();
    final sourcePath = map['sourcePath'];
    if (sourcePath is! String) {
      throw const FormatException('missing string sourcePath');
    }
    return RequiredBlob(reference: BlobReference.fromJson((map['reference'] as Map).cast<String, Object?>()), sourcePath: sourcePath);
  }

  static List<String> _affectedFromJson(String json) {
    final affectedRaw = canonicalJson.decode(utf8.encode(json));
    return [for (final id in affectedRaw as List<Object?>) id as String];
  }

  static PublicationStage _stageFromWire(String wire) =>
      PublicationStage.values.firstWhere((stage) => stage.wireName == wire, orElse: () => throw WriterStateUnusableException('unknown publication stage "$wire" in writer state'));

  static bool _bytesEqual(Uint8List a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _rollback() {
    try {
      _db.execute('ROLLBACK');
    } on Object catch (error) {
      _log.severe('writer-state rollback failed for $path', error);
    }
  }
}
