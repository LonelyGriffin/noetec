// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Reactive facade over the worker-isolate index. Also owns the journal
// watcher and suppresses already accepted file revisions.

import 'dart:async';

import 'package:command_it/command_it.dart';
import 'package:logging/logging.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/index_system/index_store.dart';
import 'package:noetec/systems/index_system/index_worker.dart';
import 'package:noetec/systems/storage_engine/storage_ports.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';

import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_watcher.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

/// Lifecycle of the bound index.
enum IndexSystemStatus {
  /// No vault is open; queries fail and rebuilds are no-ops.
  unbound,

  /// The worker isolate owns an opened (possibly empty) index database.
  ready,

  /// A rebuild is running on the worker isolate.
  indexing,

  /// The last operation failed; [IndexSystem.lastError] carries why.
  error,
}

/// The derived-index system facade.
class IndexSystem implements StorageIndex {
  /// When [vaultSystem] is provided the system binds itself to the open
  /// vault automatically; when omitted it stays manual ([openForVault]).
  /// [runnerFactory] overrides runner creation (tests); a FRESH runner must
  /// be produced per bind — a disposed instance is never reused.
  IndexSystem({VaultSystem? vaultSystem, IndexRunner Function()? runnerFactory, SyncV3Watcher Function(String syncRoot)? watcherFactory, bool spawnWorkerIsolate = true})
    : _runnerFactory = runnerFactory,
      _watcherFactory = watcherFactory,
      _spawnWorkerIsolate = spawnWorkerIsolate {
    if (vaultSystem != null) {
      _subscriptions.add(vaultSystem.vaultCreated.listen(_onVaultOpened));
      _subscriptions.add(vaultSystem.closing.listen((_) => close()));
      final current = vaultSystem.currentVault.value;
      if (current != null) {
        _onVaultOpened(current);
      }
    }
  }

  final IndexRunner Function()? _runnerFactory;
  final SyncV3Watcher Function(String syncRoot)? _watcherFactory;
  final bool _spawnWorkerIsolate;
  final Logger _log = Logger('IndexSystem');

  /// The in-flight (or last completed) bind. Consumers that must not touch
  /// the vault's storage before the index is open (the sync v3 runtime) await
  /// this; it completes when the current bind attempt finishes, whether it
  /// succeeded or not.
  @override
  Future<void> get ready {
    final pending = _bindFuture;
    if (pending != null) return pending;
    return Future.value();
  }

  Future<void>? _bindFuture;

  final List<StreamSubscription<dynamic>> _subscriptions = [];
  final StreamController<SyncFileEvent> _journalEvents = StreamController<SyncFileEvent>.broadcast();

  /// Serializes commands and teardown. Errors belong to callers and do not
  /// poison the queue.
  Future<dynamic> _queue = Future<dynamic>.value();

  /// Serializes open/close/reset separately from commands. Actions read the
  /// current runner when they execute, not when they are queued.
  Future<void> _lifecycle = Future<void>.value();

  /// Rejects commands during lifecycle transitions. Only the latest request
  /// may clear this flag; [_lifecycleSeq] prevents stale requests doing so.
  bool _closing = false;

  /// Identifies the latest lifecycle request so a stale bind cannot expose its
  /// runner or clear [_closing].
  int _lifecycleSeq = 0;

  IndexRunner? _runner;
  String? _indexFilePath;
  SyncV3Watcher? _watcher;
  StreamSubscription<SyncFileEvent>? _watcherSubscription;

  // ------------------------------------------------------------- notifiers

  final CustomValueNotifier<IndexSystemStatus> status = CustomValueNotifier<IndexSystemStatus>(IndexSystemStatus.unbound);
  final CustomValueNotifier<IndexRebuildSummary?> lastRebuild = CustomValueNotifier<IndexRebuildSummary?>(null);
  final CustomValueNotifier<String?> lastError = CustomValueNotifier<String?>(null);

  /// The sync v3 watcher of the bound vault, or null while unbound.
  SyncV3Watcher? get watcher => _watcher;

  /// Raw journal-area events of the bound watcher (stage 7 hooks the sync
  /// pipeline here; the index itself only needs the accepted revisions).
  @override
  Stream<SyncFileEvent> get journalEvents => _journalEvents.stream;

  @override
  bool get isBound => _runner != null && !_closing;

  @override
  String? get storageIndexError => lastError.value;

  String? get indexFilePath => _indexFilePath;

  // --------------------------------------------------------------- binding

  void _onVaultOpened(VaultEntity vault) {
    // Fire-and-forget: binding is async (worker isolate spawn) and the
    // notifiers expose progress. openForVault reports its own failures via
    // notifiers and never rethrows, so this cannot become an uncaught
    // async error.
    _bindFuture = openForVault(vault.rootPath);
    unawaited(_bindFuture);
  }

  /// Serializes one lifecycle action after all previously queued ones.
  /// The returned future carries the action's error (if any); the internal
  /// chain swallows it so the queue survives.
  Future<void> _serializeLifecycle(Future<void> Function() action) {
    final run = _lifecycle.then((_) => action());
    _lifecycle = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<IndexRunner> _createRunner() => _runnerFactory != null
      ? Future.value(_runnerFactory())
      : _spawnWorkerIsolate
      ? IsolateIndexRunner.spawn()
      : Future.value(InlineIndexRunner());

  /// Binds the system to a vault root: spawns the worker isolate (when
  /// configured), opens `.noetec/cache/index.sqlite` inside it, and starts
  /// the sync v3 watcher over the vault's `.sync` area. Failures are
  /// reported through [status]/[lastError] and the log — never rethrown.
  @override
  Future<void> openForVault(String vaultRoot) {
    final request = ++_lifecycleSeq;
    _closing = true;
    return _serializeLifecycle(() async {
      await _teardownAll();
      final indexFilePath = IndexStore.indexFilePathFor(vaultRoot);
      IndexRunner? runner;
      try {
        runner = await _createRunner();
        await runner.send(IndexOpenCommand(indexFilePath));
      } on Object catch (error, stackTrace) {
        _log.severe('failed to open the derived index at $indexFilePath', error, stackTrace);
        status.value = IndexSystemStatus.error;
        lastError.value = 'failed to open the derived index: $error';
        await runner?.dispose();
        return;
      }
      if (request != _lifecycleSeq) {
        // A newer lifecycle request superseded this bind while the runner
        // was being created: never expose it (and keep [_closing] — the
        // newer request owns the teardown of everything).
        await runner.dispose();
        return;
      }
      _runner = runner;
      _indexFilePath = indexFilePath;
      _attachWatcher(p.join(vaultRoot, '.sync'));
      _closing = false;
      status.value = IndexSystemStatus.ready;
      lastError.value = null;
    });
  }

  void _attachWatcher(String syncRoot) {
    final factory = _watcherFactory;
    _watcher = factory == null ? SyncV3Watcher(scanner: IoSyncDirectoryScanner(syncRoot: syncRoot)) : factory(syncRoot);
    _watcherSubscription = _watcher!.events.listen((event) {
      _journalEvents.add(event);
    });
    _watcher!.start();
  }

  /// Unbinds: stops the watcher and disposes the worker isolate together
  /// with its database handle. The index FILE stays on disk — closing is
  /// not deletion. [_closing] is set synchronously so no command accepted
  /// after close() was requested can grab the runner being torn down.
  Future<void> close() {
    _lifecycleSeq++;
    _closing = true;
    return _serializeLifecycle(_teardownAll);
  }

  /// Tears down the binding (watcher + runner). Reads the fields when it
  /// RUNS under the lifecycle queue, so it always disposes the CURRENT
  /// binding — never one a queued open already replaced.
  Future<void> _teardownAll() async {
    await _watcherSubscription?.cancel();
    _watcherSubscription = null;
    _watcher?.dispose();
    _watcher = null;
    await _teardownRunner();
    status.value = IndexSystemStatus.unbound;
  }

  /// Closes and disposes only the runner (the watcher keeps running). The
  /// close command goes through the SAME queue as every other command, so
  /// it always runs after already-queued work and before dispose — the
  /// Database is never touched concurrently and no queued command is left
  /// executing against a half-closed runner.
  Future<void> _teardownRunner() async {
    final runner = _runner;
    _runner = null;
    _indexFilePath = null;
    if (runner != null) {
      try {
        await _enqueueOnQueue(() => runner.send(const IndexCloseCommand()));
      } on Object {
        // The isolate is being torn down anyway.
      }
      await runner.dispose();
    }
  }

  /// The safe, supported reset: deletes ONLY the disposable index file
  /// (and its WAL/SHM companions) and reopens an empty index. Writer state
  /// (`.noetec/state.sqlite`), the journal, and unsaved
  /// branches are untouched — losing the index loses optimization and the
  /// cached remote positions (accepted rollback risk, §10), never data.
  Future<void> resetIndex() {
    final request = ++_lifecycleSeq;
    _closing = true;
    return _serializeLifecycle(() async {
      final path = _indexFilePath;
      if (path == null || _runner == null) {
        throw StateError('index is not bound to a vault');
      }
      // Waits for queued commands and closes the old runner before the
      // file is deleted.
      await _teardownRunner();
      IndexStore.deleteIndexFiles(path);
      final fresh = await _createRunner();
      try {
        await fresh.send(IndexOpenCommand(path));
      } on Object {
        await fresh.dispose();
        rethrow;
      }
      if (request != _lifecycleSeq) {
        // Superseded while reopening: hand nothing to the newer request.
        await fresh.dispose();
        return;
      }
      _runner = fresh;
      _indexFilePath = path;
      _closing = false;
      status.value = IndexSystemStatus.ready;
    });
  }

  // -------------------------------------------------------------- commands

  /// Runs [action] after every previously queued command, keeping the
  /// queue chain error-free (errors belong to the returned future's caller).
  Future<T> _enqueueOnQueue<T>(Future<T> Function() action) {
    final future = _queue.then((_) => action());
    _queue = future.then((_) {}, onError: (_) {});
    return future;
  }

  Future<T> _run<T>(IndexWorkerCommand command) {
    final runner = _runner;
    if (runner == null || _closing) {
      throw StateError('index is not bound to a vault');
    }
    return _enqueueOnQueue(() => runner.send(command)).then<T>((value) => value as T);
  }

  /// Replays verified segments and atomically replaces derived state and
  /// positions after a successful merge. Writer state and WAL are untouched.
  Future<IndexRebuildSummary> rebuildFromJournal({required Map<StreamId, List<VerifiedSegment>> segmentsByStream, Set<String> availableBlobs = const {}}) async {
    _requireBound();
    status.value = IndexSystemStatus.indexing;
    try {
      final summary = await _run<IndexRebuildSummary>(IndexRebuildFromJournalCommand(segmentsByStream: segmentsByStream, availableBlobs: availableBlobs));
      lastRebuild.value = summary;
      lastError.value = null;
      status.value = IndexSystemStatus.ready;
      // A revision is accepted only when every transaction of the batch
      // merged: a segment with pending/rejected transactions must stay
      // visible to the watcher so the next round retries it.
      if (summary.pendingTransactions == 0 && summary.rejections.isEmpty) {
        _markAcceptedRevisions(segmentsByStream);
      }
      return summary;
    } on Object catch (error, stackTrace) {
      _log.severe('index rebuild failed', error, stackTrace);
      status.value = IndexSystemStatus.error;
      lastError.value = 'index rebuild failed: $error';
      rethrow;
    }
  }

  /// Replaces the index from a caller-supplied merge-state (used after a full
  /// rebuild: bind, recovery, coverage-gap heal). Cached stream positions are
  /// preserved; the normalized merge-state cache is written atomically with
  /// the derived tables.
  @override
  Future<IndexRebuildSummary> rebuildFromState(MergeState state, {List<IndexSegment> segments = const [], Set<String> availableBlobs = const {}}) async {
    _requireBound();
    status.value = IndexSystemStatus.indexing;
    try {
      final summary = await _run<IndexRebuildSummary>(IndexRebuildFromStateCommand(state: state, segments: segments, availableBlobs: availableBlobs));
      lastRebuild.value = summary;
      lastError.value = null;
      status.value = IndexSystemStatus.ready;
      return summary;
    } on Object catch (error, stackTrace) {
      _log.severe('index rebuild from state failed', error, stackTrace);
      status.value = IndexSystemStatus.error;
      lastError.value = 'index rebuild failed: $error';
      rethrow;
    }
  }

  /// Incrementally applies transactions to affected blocks and related rows.
  /// State, cache and supplied [positions] commit in one SQL transaction.
  @override
  Future<IndexRebuildSummary> applyTransactions({
    required MergeState state,
    required List<SyncTransaction> applied,
    List<IndexSegment> segments = const [],
    Set<String> availableBlobs = const {},
    List<IndexStreamPosition> positions = const [],
  }) async {
    _requireBound();
    status.value = IndexSystemStatus.indexing;
    try {
      final summary = await _run<IndexRebuildSummary>(
        IndexApplyTransactionsCommand(state: state, applied: applied, segments: segments, availableBlobs: availableBlobs, positions: positions),
      );
      lastRebuild.value = summary;
      lastError.value = null;
      status.value = IndexSystemStatus.ready;
      return summary;
    } on Object catch (error, stackTrace) {
      _log.severe('incremental index apply failed', error, stackTrace);
      status.value = IndexSystemStatus.error;
      lastError.value = 'incremental index apply failed: $error';
      rethrow;
    }
  }

  String _streamKey(StreamId stream) => stream.canonical;

  /// Records the accepted revision of every processed segment file on the
  /// watcher: a redelivery of identical content (fresh stamp, or delete +
  /// recreate) must not re-emit an event for it. Called only for batches
  /// that merged completely (see rebuildFromJournal).
  void _markAcceptedRevisions(Map<StreamId, List<VerifiedSegment>> segmentsByStream) {
    final watcher = _watcher;
    if (watcher == null) {
      return;
    }
    for (final entry in segmentsByStream.entries) {
      final streamCanonical = _streamKey(entry.key);
      for (final segment in entry.value) {
        final fileName = segment.isSealed ? sealedSegmentFileName(segment.segmentId) : activeSegmentFileName(segment.segmentId);
        // The raw file digest is transport bookkeeping for the watcher
        // only, never a head identity.
        watcher.markAccepted('$syncStreamsDirName/$streamCanonical/$fileName', segmentFileHash(segment.fileBytes));
      }
    }
  }

  void _requireBound() {
    if (_runner == null || _closing) {
      throw StateError('index is not bound to a vault');
    }
  }

  // --------------------------------------------------------------- queries

  Future<List<Backlink>> backlinks(String targetId) => _run(IndexBacklinksCommand(targetId));

  Future<List<SearchHit>> search(String text, {int limit = 100}) => _run(IndexSearchCommand(text, limit: limit));

  Future<List<BlockQueryHit>> queryBlocks(BlockQuery query) => _run(IndexQueryBlocksCommand(query));

  Future<List<CalendarEntry>> calendarEntries({required String from, required String to}) => _run(IndexCalendarCommand(from: from, to: to));

  /// The computed occurrences of a ref/query block, resolved to their home
  /// blocks. Computed from the index on every call; never written back into
  /// the tree (§5 invariants 5–8).
  Future<List<Occurrence>> occurrencesOf(String blockId) => _run(IndexOccurrencesCommand(blockId));

  /// The cached remote verification positions (§10).
  @override
  Future<List<IndexStreamPosition>> positions() => _run(const IndexPositionsCommand());

  /// The compact merge-state cache of the last successful rebuild, or `null`
  /// when the cache row is absent, corrupt, or of an unknown format. The
  /// result is REBUILDABLE state, never an authority: a caller that
  /// cannot prove it consistent with the verified bytes and the cached
  /// positions MUST ignore it and fully materialize from the journal.
  @override
  Future<MergeState?> loadMergeStateCache() async {
    if (!isBound) {
      await ready;
    }
    if (!isBound) return null;
    try {
      return await _run<MergeState?>(const IndexLoadMergeStateCacheCommand());
    } on Object catch (error) {
      _log.warning('merge-state cache could not be read from the index: $error');
      return null;
    }
  }

  /// Replaces the cached remote verification positions (§10): the pipeline
  /// advanced them during a live sync round and the cache survives restarts,
  /// so stale deliveries can never roll accepted state back.
  @override
  Future<void> savePositions(List<IndexStreamPosition> positions) => _run(IndexSavePositionsCommand(positions));

  Future<void> dispose() async {
    _lifecycleSeq++;
    _closing = true;
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    // Let in-flight lifecycle actions and commands settle before teardown
    // so dispose never races them.
    await _lifecycle;
    await _queue;
    await close();
    await _journalEvents.close();
  }
}
