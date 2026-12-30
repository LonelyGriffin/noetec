// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Executes index commands on one isolate. SQLite handles are opened and used
// only there; the production runner is isolated, the inline runner is for
// tests and platforms without isolate support.

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:logging/logging.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/index_system/index_store.dart';
import 'package:noetec/systems/index_system/merge_state_indexer.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/merge_state_codec.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';

/// One command sent to the index worker. Every payload is plain data
/// (sendable across isolates).
sealed class IndexWorkerCommand {
  const IndexWorkerCommand();
}

final class IndexOpenCommand extends IndexWorkerCommand {
  const IndexOpenCommand(this.dbPath);

  final String dbPath;
}

final class IndexCloseCommand extends IndexWorkerCommand {
  const IndexCloseCommand();
}

/// Replaces the index content from a caller-supplied merge-state (a live
/// pipeline hands over its merged state; positions are untouched). The
/// normalized merge-state cache is written in the SAME transaction as the
/// derived tables, so a crash can never leave a state cache inconsistent
/// with the rows derived from it.
final class IndexRebuildFromStateCommand extends IndexWorkerCommand {
  IndexRebuildFromStateCommand({required this.state, this.segments = const [], this.availableBlobs = const {}});

  final MergeState state;
  final List<IndexSegment> segments;
  final Set<String> availableBlobs;
}

/// The INCREMENTAL apply of one applied transaction set (a local save or a
/// sync round's merged suffix): only the affected blocks' derived rows, the
/// related conflict/segment rows, the normalized current-state cache rows of
/// exactly those blocks, and (when supplied) the cached stream positions are
/// written — everything
/// in ONE SQL transaction. The worker derives the affected set from the
/// transactions and the post-merge state: structural changes (create,
/// placement, delete, resolve) expand to the whole displayed subtree, a
/// content-only set touches exactly its blocks.
final class IndexApplyTransactionsCommand extends IndexWorkerCommand {
  IndexApplyTransactionsCommand({required this.state, required this.applied, this.segments = const [], this.availableBlobs = const {}, this.positions = const []});

  /// The post-merge merge-state (the worker re-derives affected rows from it).
  final MergeState state;

  /// The transactions that became applied with this apply, in apply order.
  final List<SyncTransaction> applied;

  final List<IndexSegment> segments;
  final Set<String> availableBlobs;

  /// When non-empty, replaces the cached stream positions in the SAME
  /// transaction (a sync round advanced them together with the merge).
  final List<IndexStreamPosition> positions;
}

/// Reads the compact merge-state cache row (warm restart). Returns the
/// decoded merge-state, or `null` when the row is absent, corrupt, or of an
/// unknown format — the caller then takes the safe full-materialization
/// path. A corrupt/unknown row is cleared so the next bind does not decode
/// it again.
final class IndexLoadMergeStateCacheCommand extends IndexWorkerCommand {
  const IndexLoadMergeStateCacheCommand();
}

/// Full rebuild from the shared journal (verified segments replayed from
/// seq 1). Runs the rebuilder on the worker isolate, restores cached remote
/// positions from the index first, and persists the advanced positions back
/// — the position cache only ever moves together with a successful merge
/// (openspec/reference/sync-transactions-v3.md §10).
final class IndexRebuildFromJournalCommand extends IndexWorkerCommand {
  IndexRebuildFromJournalCommand({required this.segmentsByStream, this.availableBlobs = const {}});

  final Map<StreamId, List<VerifiedSegment>> segmentsByStream;
  final Set<String> availableBlobs;
}

final class IndexBacklinksCommand extends IndexWorkerCommand {
  const IndexBacklinksCommand(this.target);

  final String target;
}

final class IndexSearchCommand extends IndexWorkerCommand {
  const IndexSearchCommand(this.text, {this.limit = 100});

  final String text;
  final int limit;
}

final class IndexQueryBlocksCommand extends IndexWorkerCommand {
  const IndexQueryBlocksCommand(this.query);

  final BlockQuery query;
}

final class IndexCalendarCommand extends IndexWorkerCommand {
  const IndexCalendarCommand({required this.from, required this.to});

  /// Inclusive range, `yyyy-mm-dd`.
  final String from;
  final String to;
}

final class IndexOccurrencesCommand extends IndexWorkerCommand {
  const IndexOccurrencesCommand(this.blockId);

  final String blockId;
}

final class IndexPositionsCommand extends IndexWorkerCommand {
  const IndexPositionsCommand();
}

/// Replaces the cached remote verification positions (the ONLY way they
/// change outside a journal rebuild).
final class IndexSavePositionsCommand extends IndexWorkerCommand {
  const IndexSavePositionsCommand(this.positions);

  final List<IndexStreamPosition> positions;
}

/// Runs [IndexWorkerCommand]s and returns their results.
abstract interface class IndexRunner {
  Future<Object?> send(IndexWorkerCommand command);

  Future<void> dispose();
}

/// The synchronous command handler: owns the [IndexStore] and executes
/// every command. Runs either inside the spawned isolate or inline.
final class IndexWorkerHandler {
  IndexWorkerHandler();

  static final Logger _log = Logger('IndexWorker');

  IndexStore? _store;

  /// Opens the database, discarding and recreating it on a schema mismatch
  /// or corruption — the index is fully rebuildable, so an unusable file is
  /// a reset signal, never a data loss (the opposite of writer state).
  void open(String dbPath) {
    close();
    try {
      _store = IndexStore.open(dbPath);
    } on IndexUnusableException catch (error) {
      _log.info('discarding unusable index at $dbPath: ${error.message}');
      IndexStore.deleteIndexFiles(dbPath);
      _store = IndexStore.open(dbPath);
    }
  }

  void close() {
    _store?.close();
    _store = null;
  }

  IndexStore get _require {
    final store = _store;
    if (store == null) {
      throw StateError('index is not open');
    }
    return store;
  }

  Object? handle(IndexWorkerCommand command) {
    switch (command) {
      case IndexOpenCommand(:final dbPath):
        open(dbPath);
        return null;
      case IndexCloseCommand():
        close();
        return null;
      case IndexRebuildFromStateCommand(:final state, :final segments, :final availableBlobs):
        final snapshot = MergeStateIndexer().build(state, segments: segments, availableBlobs: availableBlobs);
        _require.commitRebuild(snapshot, cache: const MergeStateCodec().encodeRows(state));
        return IndexRebuildSummary(
          appliedTransactions: state.transactions.length,
          pendingTransactions: 0,
          rejections: const [],
          blockCount: snapshot.blocks.length,
          indexedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
      case IndexApplyTransactionsCommand(:final state, :final applied, :final segments, :final availableBlobs, :final positions):
        return _applyTransactions(state, applied, segments, availableBlobs, positions);
      case IndexLoadMergeStateCacheCommand():
        return _loadMergeStateCache();
      case IndexRebuildFromJournalCommand(:final segmentsByStream, :final availableBlobs):
        return _rebuildFromJournal(segmentsByStream, availableBlobs);
      case IndexBacklinksCommand(:final target):
        return _require.backlinks(target);
      case IndexSearchCommand(:final text, :final limit):
        return _require.search(text, limit: limit);
      case IndexQueryBlocksCommand(:final query):
        return _require.queryBlocks(query);
      case IndexCalendarCommand(:final from, :final to):
        return _require.calendarEntries(from: from, to: to);
      case IndexOccurrencesCommand(:final blockId):
        return _require.occurrencesOf(blockId);
      case IndexPositionsCommand():
        return _require.positions();
      case IndexSavePositionsCommand(:final positions):
        _require.savePositions(positions);
        return null;
    }
  }

  /// Restores the compact merge-state cache (warm restart). `null` means
  /// "no usable cache" — absent rows, format mismatch, failed per-row
  /// integrity check, or decode failure (corrupt rows are cleared; the
  /// disposable cache only is touched).
  MergeState? _loadMergeStateCache() {
    final store = _store;
    if (store == null) {
      return null;
    }
    final rows = store.mergeStateCacheRows();
    if (rows == null) {
      // Absent rows are the normal cold case; a FORMAT mismatch is worth a
      // log line (a corrupt row hash returns null as well — indistinguishable
      // here, both are "no cache" by design).
      store.clearMergeStateCache();
      return null;
    }
    try {
      return const MergeStateCodec().decodeRows(rows);
    } on Object catch (error) {
      _log.info('discarding undecodable merge-state cache rows ($error); the next bind fully materializes');
      store.clearMergeStateCache();
      return null;
    }
  }

  /// The incremental index apply of one applied transaction set: derives the
  /// affected block set (structural changes expand to the displayed subtree),
  /// builds the per-block rows and the conflict delta on the worker
  /// isolate, and commits everything atomically with the normalized
  /// merge-state cache patch and the supplied positions.
  IndexRebuildSummary _applyTransactions(
    MergeState state,
    List<SyncTransaction> applied,
    List<IndexSegment> segments,
    Set<String> availableBlobs,
    List<IndexStreamPosition> positions,
  ) {
    final store = _require;
    final indexer = MergeStateIndexer();
    const codec = MergeStateCodec();

    var structural = false;
    final changed = <String>{};
    for (final tx in applied) {
      for (final change in tx.changes) {
        changed.add(change.blockId);
        if (change is! FieldValueChange && change is! DeletePropertyChange) {
          structural = true;
        }
      }
    }

    // Structural propagation: a moved/deleted/created block changes the
    // displayed page/parent of its WHOLE subtree, so the affected set
    // expands to all displayed descendants. Content-only applies touch
    // exactly their blocks.
    final affected = <String>{...changed};
    if (structural) {
      final children = <String, List<String>>{};
      for (final blockId in state.blocks.keys) {
        final parent = state.displayedParent(blockId);
        if (parent != null) {
          children.putIfAbsent(parent, () => []).add(blockId);
        }
      }
      final queue = changed.toList();
      while (queue.isNotEmpty) {
        for (final child in children[queue.removeLast()] ?? const <String>[]) {
          if (affected.add(child)) {
            queue.add(child);
          }
        }
      }
    }

    final sortedAffected = affected.toList()..sort();
    final blocks = <IndexBlock>[];
    final properties = <IndexProperty>[];
    final references = <IndexReference>[];
    final tombstones = <IndexTombstone>[];
    final blobs = <IndexBlob>[];
    final viewPlacements = <IndexViewPlacement>[];
    final cacheBlocks = <String, String>{};
    for (final blockId in sortedAffected) {
      final rows = indexer.indexBlock(state, blockId, availableBlobs: availableBlobs);
      blocks.add(rows.block);
      properties.addAll(rows.properties);
      references.addAll(rows.references);
      blobs.addAll(rows.blobs);
      viewPlacements.addAll(rows.viewPlacements);
      if (rows.tombstone != null) {
        tombstones.add(rows.tombstone!);
      }
      cacheBlocks[blockId] = codec.encodeBlockRow(state.blocks[blockId]!);
    }

    final patch = IndexIncrementalPatch(
      blockIds: sortedAffected,
      blocks: blocks,
      properties: properties,
      references: references,
      tombstones: tombstones,
      blobs: blobs,
      viewPlacements: viewPlacements,
      conflicts: structural ? indexer.buildConflicts(state) : _fieldConflictsOf(state, changed),
      replaceAllConflicts: structural,
      segments: segments,
      schemaSnapshotJson: _encodeJson(state.schemasSnapshot()),
    );
    final cachePatch = MergeStateCachePatch(
      schemasJson: codec.encodeSchemasJson(state.schemas),
      upsertBlocks: cacheBlocks,
      streamHeads: state.streamHeads,
      identityConflictsJson: codec.encodeIdentityConflictsJson(state),
    );
    store.applyIncremental(patch, cache: cachePatch, positions: positions);
    return IndexRebuildSummary(
      appliedTransactions: applied.length,
      pendingTransactions: 0,
      rejections: const [],
      blockCount: blocks.length,
      indexedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// The field-conflict rows of exactly [blockIds] (the content-only
  /// conflict delta): structural and identity conflicts cannot appear
  /// without a structural change, which takes the full-conflicts path.
  List<IndexConflict> _fieldConflictsOf(MergeState state, Set<String> blockIds) {
    final conflicts = <IndexConflict>[];
    for (final blockId in blockIds.toList()..sort()) {
      final block = state.blocks[blockId];
      if (block == null || block.identityConflicted) {
        continue;
      }
      for (final (field, fieldState) in block.versionedFields) {
        if (fieldState.headKeys.length > 1) {
          final conflict = FieldConflict(blockId: blockId, field: field, versions: [for (final headKey in fieldState.headKeys) fieldState.versions[headKey]!]);
          conflicts.add(
            IndexConflict(
              kind: 'field',
              blockId: blockId,
              field: field,
              versionsJson: _encodeJson([
                for (final version in conflict.versions)
                  {
                    'version': version.version.canonical,
                    'value': MergeState.encodeStoredValue(version.value),
                    'base': [for (final base in version.base) base.canonical],
                  },
              ]),
              detailJson: '{}',
            ),
          );
        }
      }
    }
    return conflicts;
  }

  static String _encodeJson(Object? value) => utf8.decode(canonicalJson.encode(value));

  IndexRebuildSummary _rebuildFromJournal(Map<StreamId, List<VerifiedSegment>> segmentsByStream, Set<String> availableBlobs) {
    final store = _require;

    // Restore the cached remote verification positions (openspec/reference/sync-transactions-v3.md §10): they are the
    // rollback-protection knowledge, so a content rebuild preserves them.
    // After an index deletion they are simply absent — the accepted risk:
    // the device may then accept an older correctly signed history.
    final tracker = StreamPositionTracker();
    for (final row in store.positions()) {
      tracker.advanceTo(
        StreamId.parse(row.streamId),
        StreamHeadPosition(
          lastVerifiedSeq: row.lastVerifiedSeq,
          segmentId: row.segmentId,
          firstSeq: row.firstSeq,
          contentHash: row.contentHash,
          coveredBytes: row.coveredBytes,
          isActive: row.isActive,
        ),
      );
      if (row.suspended) {
        tracker.suspend(StreamId.parse(row.streamId));
      }
    }

    final state = MergeState();
    final result = SyncStateRebuilder().rebuild(segmentsByStream, into: state, tracker: tracker);

    final indexSegments = [
      for (final entry in segmentsByStream.entries)
        for (final segment in entry.value)
          IndexSegment(
            streamId: entry.key.canonical,
            segmentId: segment.segmentId,
            firstSeq: segment.firstSeq,
            lastSeq: segment.lastSeq,
            fileHash: segmentFileHash(segment.fileBytes),
            sealed: segment.isSealed,
            coveredBytes: segment.coveredBytes,
          ),
    ];
    final snapshot = MergeStateIndexer().build(state, segments: indexSegments, availableBlobs: availableBlobs);
    final positions = [
      for (final entry in tracker.positions.entries)
        IndexStreamPosition(
          streamId: entry.key.canonical,
          lastVerifiedSeq: entry.value.lastVerifiedSeq,
          segmentId: entry.value.segmentId,
          firstSeq: entry.value.firstSeq,
          contentHash: entry.value.contentHash,
          coveredBytes: entry.value.coveredBytes,
          isActive: entry.value.isActive,
          suspended: tracker.isSuspended(entry.key),
        ),
    ];
    // One transaction for the derived tables, the normalized merge-state
    // cache rows, and the advanced positions — a crash can never leave
    // positions ahead of the cached state (warm restart requires state ⊇
    // positions).
    store.commitRebuild(snapshot, cache: const MergeStateCodec().encodeRows(state), positions: positions);
    return IndexRebuildSummary(
      appliedTransactions: result.applied,
      pendingTransactions: result.pending.length,
      rejections: result.rejections,
      blockCount: snapshot.blocks.length,
      indexedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }
}

/// Production runner: a dedicated worker isolate owns the database.
final class IsolateIndexRunner implements IndexRunner {
  IsolateIndexRunner._(this._isolate, this._commands);

  Isolate? _isolate;
  final SendPort _commands;
  final Map<int, Completer<Object?>> _pending = {};
  int _nextId = 0;
  bool _dead = false;
  StreamSubscription<dynamic>? _subscription;
  StreamSubscription<dynamic>? _errorSubscription;
  StreamSubscription<dynamic>? _exitSubscription;
  ReceivePort? _responsePort;
  ReceivePort? _errorPort;
  ReceivePort? _exitPort;

  /// Spawns the worker isolate and completes the startup handshake.
  /// [handshakeTimeout] bounds the wait for the isolate's command port, so
  /// a dead or slow-starting isolate can never hang [IndexSystem.openForVault]
  /// forever; spawn/timeout failures kill the isolate and rethrow.
  static Future<IsolateIndexRunner> spawn({Duration handshakeTimeout = const Duration(seconds: 15)}) async {
    final init = ReceivePort();
    final errors = ReceivePort();
    final exits = ReceivePort();
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(_isolateMain, init.sendPort, debugName: 'noetec-index', onError: errors.sendPort, onExit: exits.sendPort);
    } on Object {
      init.close();
      errors.close();
      exits.close();
      rethrow;
    }

    final SendPort commands;
    try {
      final first = init.first;
      commands = await first.timeout(handshakeTimeout, onTimeout: () => throw TimeoutException('index worker isolate did not finish its startup handshake', handshakeTimeout));
    } on Object {
      isolate.kill(priority: Isolate.immediate);
      init.close();
      errors.close();
      exits.close();
      rethrow;
    }
    init.close();

    final runner = IsolateIndexRunner._(isolate, commands);
    final responsePort = ReceivePort();
    runner
      .._responsePort = responsePort
      .._errorPort = errors
      .._exitPort = exits;
    runner._subscription = responsePort.listen(runner._dispatch);
    commands.send(responsePort.sendPort);

    // Uncaught errors in the isolate and its exit both fail every pending
    // command instead of leaving callers hanging on a dead worker.
    runner._errorSubscription = errors.listen((message) {
      final error = message is List && message.isNotEmpty ? message[0] : StateError('index worker isolate reported an error');
      final stackTrace = message is List && message.length > 1 && message[1] is StackTrace ? message[1] as StackTrace : StackTrace.current;
      runner._failAll(error is Exception ? error : StateError('index worker isolate error: $error'), stackTrace);
    });
    runner._exitSubscription = exits.listen((_) {
      runner._failAll(StateError('index worker isolate exited unexpectedly'), StackTrace.current);
    });
    return runner;
  }

  void _failAll(Object error, StackTrace stackTrace) {
    _dead = true;
    final pending = _pending.values.toList();
    _pending.clear();
    for (final completer in pending) {
      completer.completeError(error, stackTrace);
    }
  }

  void _dispatch(dynamic message) {
    if (message is! List || message.length != 2) {
      return;
    }
    final id = message[0] as int;
    final outcome = message[1];
    final completer = _pending.remove(id);
    if (completer == null) {
      return;
    }
    if (outcome is _WorkerError) {
      completer.completeError(outcome.error, outcome.stackTrace);
    } else {
      completer.complete(outcome);
    }
  }

  @override
  Future<Object?> send(IndexWorkerCommand command) async {
    if (_dead) {
      throw StateError('index worker isolate is not available');
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _commands.send([id, command]);
    return completer.future;
  }

  @override
  Future<void> dispose() async {
    await _subscription?.cancel();
    await _errorSubscription?.cancel();
    await _exitSubscription?.cancel();
    _responsePort?.close();
    _errorPort?.close();
    _exitPort?.close();
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _failAll(StateError('index worker isolate was disposed'), StackTrace.current);
  }

  static void _isolateMain(SendPort initPort) {
    final handler = IndexWorkerHandler();
    final commandPort = ReceivePort();
    SendPort? replyPort;
    commandPort.listen((message) {
      if (message is SendPort) {
        replyPort = message;
        return;
      }
      if (message is! List || message.length != 2 || replyPort == null) {
        return;
      }
      final id = message[0] as int;
      final command = message[1];
      try {
        replyPort!.send([id, handler.handle(command as IndexWorkerCommand)]);
      } catch (error, stackTrace) {
        replyPort!.send([id, _WorkerError(error, stackTrace)]);
      }
    });
    initPort.send(commandPort.sendPort);
  }
}

final class _WorkerError {
  _WorkerError(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;
}

/// Test/lightweight runner: executes commands in the calling isolate. The
/// same [IndexWorkerHandler] code path runs; only the transport differs.
final class InlineIndexRunner implements IndexRunner {
  InlineIndexRunner();

  final IndexWorkerHandler _handler = IndexWorkerHandler();

  @override
  Future<Object?> send(IndexWorkerCommand command) async {
    // Microtask boundary so callers observe the same async shape as with
    // the isolate runner.
    await null;
    try {
      return _handler.handle(command);
    } catch (error, stackTrace) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  Future<void> dispose() async {
    _handler.close();
  }
}
