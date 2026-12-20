// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Runtime for one open vault: journal publication, remote merge, in-memory
// pages and the derived index. The signed journal is authoritative; writer
// state is irreplaceable and is never silently recreated.
//
// Publication order: durable outbox + own head → blobs → journal → merge/index
// → completion. An interrupted publication resumes from the outbox on the next
// bind.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/canonical_json.dart' as canonical;
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/service/json_values.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_record.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/registry_system/registry_service_port.dart';
import 'package:noetec/systems/storage_engine/page_source_port.dart';
import 'package:noetec/systems/storage_engine/storage_ports.dart';
import 'package:noetec/systems/storage_engine/storage_value.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/stream_v3_system/verified_stream_reader.dart';
import 'package:noetec/systems/sync_v3_system/blob_publication.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/journal_causal_history.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/owner_journal.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_v3_system/sync_authorization.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_watcher.dart';
import 'package:path/path.dart' as p;

/// Lifecycle of the bound vault runtime.
enum SyncV3Status { unbound, initializing, ready, error }

/// What changed after one applied round (a local save publication or a remote
/// sync merge). [affectedPageIds] are the page roots whose materialized content
/// changed; listeners refresh open CLEAN pages from the engine only when
/// [remote] is true — a local save's open pages already show the edits.
final class SyncV3Round {
  SyncV3Round({required Set<String> affectedPageIds, required this.remote, Set<String> removedPageIds = const {}})
    : affectedPageIds = Set.unmodifiable(affectedPageIds),
      removedPageIds = Set.unmodifiable(removedPageIds);

  /// Page roots whose materialized content changed.
  final Set<String> affectedPageIds;

  /// Page roots provably retired in merge-state: open clean pages must close
  /// instead of keeping stale content, and the pages panel drops them.
  final Set<String> removedPageIds;

  final bool remote;
}

/// The outcome of one save publication (§12).
final class SavePublication {
  SavePublication._({required this.transaction, required this.affectedPageIds, required this.removedPageIds, required this.recoveryContinued});

  /// The published transaction (durable in the journal).
  final SyncTransaction transaction;

  /// Every page root whose materialized content this save changed.
  final Set<String> affectedPageIds;

  /// Page roots provably retired by this save.
  final Set<String> removedPageIds;

  /// True when this call continued a crash-interrupted publication instead of
  /// building a new transaction (the durable outbox already existed).
  final bool recoveryContinued;
}

/// A save reached the journal durably but a stage after it failed. The
/// publication stays recovery pending in the outbox; the caller surfaces the
/// error and the next bind continues the stage chain — an intermediate state
/// is never reported as an ordinary clean save.
class SaveStageException implements Exception {
  SaveStageException(this.stage, this.reason);

  final String stage;
  final Object reason;

  @override
  String toString() => 'SaveStageException at $stage: $reason';
}

/// Loads the exact bytes of one segment file of the local `.sync` mirror.
/// Production reads the file; tests inject counting/failing loaders to prove
/// which files a bind actually reads.
typedef SegmentFileBytesLoader = Future<List<int>> Function(String nativePath);

/// Writer state is missing or unusable: the old stream can never be
/// continued. The ONLY legal recovery is [VaultWriter.recoverLostWriterState]
/// (a new device identity and a new stream from seq 1, §10).
class WriterStateLostException implements Exception {
  WriterStateLostException(this.reason);

  final String reason;

  @override
  String toString() => 'WriterStateLostException: $reason';
}

/// The result of a successful warm restore: the compact merge-state from
/// the index cache after the incremental catch-up, the tracker (positions
/// may have advanced for fully merged tails), and human-readable notes
/// (rejections, pending causality, fresh suspensions).
final class _WarmRestoreResult {
  _WarmRestoreResult({required this.state, required this.tracker, required List<SyncTransaction> applied, required List<String> notes})
    : applied = List.unmodifiable(applied),
      notes = List.unmodifiable(notes);

  final MergeState state;
  final StreamPositionTracker tracker;
  final List<SyncTransaction> applied;
  final List<String> notes;
}

/// Internal: the vault was announced (currentVault set) before the owner
/// bootstrap finished, so the local identity does not exist yet. The bind
/// defers to the vaultCreated event instead of failing the vault.
class _SyncVaultNotBootstrappedYet implements Exception {
  const _SyncVaultNotBootstrappedYet();
}

/// Internal: a queued or running bind request was superseded by a newer vault
/// request, an unbind or a dispose and must not publish state or open stores.
class _BindSupersededException implements Exception {
  const _BindSupersededException();
}

final class _BindRequest {
  _BindRequest({required this.vault, required this.completer});

  final VaultEntity vault;
  final Completer<void> completer;
  bool superseded = false;
}

/// Local performance policy — segment rotation (plan §8: size/time closing
/// thresholds are local performance policy, NOT part of the security
/// contract). Chosen from the stage-8 measurements on Windows: without
/// rotation every save re-serializes and re-seals the whole growing active
/// file (~210 ms at a 1 MB segment in the profile harness), so the active
/// segment is sealed once it reaches [activeSegmentRotationBytes] and a new
/// active segment continues the same logical stream.
const int activeSegmentRotationBytes = 1024 * 1024;

class VaultWriter implements StoragePageSource {
  VaultWriter({
    required StorageVaultLifecycle vaultSystem,
    required StorageIndex indexSystem,
    required IRegistryService registry,
    required IUserService userService,
    required IDeviceService deviceService,
    required ITrustStore trustStore,
    required ICryptoService crypto,
    required IIdService idService,
    required StorageClock hlcService,
    SyncTransport Function(String syncRoot)? transportFactory,
    SegmentPublisher? segmentPublisher,
    SegmentFileBytesLoader? segmentFileBytesLoader,
    this.syncDebounce = const Duration(milliseconds: 500),
    int activeSegmentRotationThreshold = activeSegmentRotationBytes,
    this.vaultCreatedOverride,
  }) : _vaultSystem = vaultSystem,
       _index = indexSystem,
       _registry = registry,
       _userService = userService,
       _deviceService = deviceService,
       _trustStore = trustStore,
       _crypto = crypto,
       _idService = idService,
       _hlc = hlcService,
       _transportFactory = transportFactory ?? ((syncRoot) => FileSyncTransport(remoteSyncRoot: syncRoot)),
       _segmentPublisher = segmentPublisher ?? IoSegmentPublisher(),
       _segmentFileBytesLoader = segmentFileBytesLoader ?? ((nativePath) => File(nativePath).readAsBytes()),
       _activeSegmentRotationThreshold = activeSegmentRotationThreshold {
    if (activeSegmentRotationThreshold < 1) {
      throw ArgumentError.value(activeSegmentRotationThreshold, 'activeSegmentRotationThreshold', 'must be a positive number of bytes');
    }
  }

  static Future<VaultWriter> open({
    required VaultEntity vault,
    required StorageIndex indexSystem,
    required IRegistryService registry,
    required IUserService userService,
    required IDeviceService deviceService,
    required ITrustStore trustStore,
    required ICryptoService crypto,
    required IIdService idService,
    required StorageClock clock,
    SyncTransport Function(String syncRoot)? transportFactory,
    SegmentPublisher? segmentPublisher,
    SegmentFileBytesLoader? segmentFileBytesLoader,
  }) async {
    final writer = VaultWriter(
      vaultSystem: FixedVaultLifecycle(vault),
      indexSystem: indexSystem,
      registry: registry,
      userService: userService,
      deviceService: deviceService,
      trustStore: trustStore,
      crypto: crypto,
      idService: idService,
      hlcService: clock,
      transportFactory: transportFactory,
      segmentPublisher: segmentPublisher,
      segmentFileBytesLoader: segmentFileBytesLoader,
    )..init();
    await writer.ready;
    if (writer.status.value == SyncV3Status.error) {
      final error = writer.recoveryError.value ?? 'writer failed to open the vault';
      await writer.dispose();
      throw StateError(error);
    }
    return writer;
  }

  final StorageVaultLifecycle _vaultSystem;
  final StorageIndex _index;
  final IRegistryService _registry;
  final IUserService _userService;
  final IDeviceService _deviceService;
  final ITrustStore _trustStore;
  final ICryptoService _crypto;
  final IIdService _idService;
  final StorageClock _hlc;
  final SyncTransport Function(String syncRoot) _transportFactory;
  final SegmentPublisher _segmentPublisher;
  final SegmentFileBytesLoader _segmentFileBytesLoader;

  /// Local performance policy thresholds (overridable for tests/profile;
  /// the defaults are the measured constants documented above).
  final int _activeSegmentRotationThreshold;

  /// Test-only override for the vault-creation intent behind the welcome
  /// page: production answers from the VaultSystem's vaultCreated events
  /// (see [_createdVaultId]); tests that bypass the VaultSystem creation
  /// flow inject the explicit answer here. Never a page-count heuristic: a
  /// joined device whose mirror is still empty MUST NOT create a welcome
  /// page that would duplicate the real one delivered later.
  bool Function(String vaultId)? vaultCreatedOverride;

  /// The id of the vault most recently announced through the VaultSystem's
  /// vaultCreated stream — the one-shot creation intent consumed by the
  /// welcome-page step of the matching bind.
  String? _createdVaultId;

  static final Logger _log = Logger('VaultWriter');

  final SyncV3MergeEngine _engine = SyncV3MergeEngine();
  final SyncTransactionCodec _txCodec = const SyncTransactionCodec();

  /// Debounce between a watcher burst and the sync round it triggers.
  final Duration syncDebounce;

  // ------------------------------------------------------------ state (bind)

  String? _vaultRoot;
  String? _syncRoot;
  VaultEntity? _vault;
  WriterStateStore? _store;
  StreamId? _streamId;
  String? _privateKey;
  String? _ownPublicKey;
  FileSyncRegistriesProvider? _registriesProvider;
  MergeState _state = MergeState();
  MergeState? _preservedState;
  bool _stateIsWarm = false;
  StreamPositionTracker _tracker = StreamPositionTracker();
  SyncPipeline? _pipeline;
  JournalCausalHistory? _causalHistory;
  BlobStore? _blobStore;

  /// Branches restored from the durable WAL at bind, keyed by branch ID
  /// (the page systems uses the page ID). Corrupted records are reported in
  /// [restoredBranchFailures] and left untouched in the database.
  Map<String, BranchWalRecord> restoredBranches = {};

  List<BranchLoadFailure> restoredBranchFailures = [];

  /// Streams whose cached verification frontier is not yet materialized from
  /// delivered bytes (see [historyCoverageGap]). Never weakened: the cached
  /// positions stay in place and the missing bytes retry through the
  /// ordinary sync.
  List<StreamCoverageGap> _coverageGaps = const [];

  Completer<void>? _readyCompleter;
  StreamSubscription<VaultEntity>? _vaultCreatedSub;
  StreamSubscription<SyncFileEvent>? _journalEventsSub;
  Timer? _syncDebounceTimer;
  bool _roundRunning = false;

  /// Set by a sync-round request that arrived while a round was mid-flight:
  /// the running round schedules ONE follow-up pass before finishing, so a
  /// delivery (or a healed gap) that arrived during the round is never
  /// silently dropped. Watcher bursts coalesce into a single follow-up.
  bool _roundFollowUp = false;

  /// Serializes saves and sync rounds so no observer can see a partial
  /// publication. Errors belong to each caller and do not poison the chain.
  Future<dynamic> _mutationQueue = Future<dynamic>.value();

  /// The binding generation: incremented on every (un)bind. A mutation
  /// queued under an older generation belongs to a dead binding and must
  /// not execute against the (possibly new) vault state.
  int _bindGeneration = 0;

  /// Serializes every bind, unbind, dispose and writer-state recovery. Each
  /// queued entry point calls the internal `*Serialized` methods directly
  /// inside its lifecycle action, never re-enqueueing onto this queue.
  Future<void> _lifecycleTail = Future<void>.value();

  /// Stops operations enqueued during a teardown from starting while the
  /// teardown drains the already-running mutation before closing the store.
  bool _unbinding = false;

  Future<T> _enqueueLifecycle<T>(Future<T> Function() action) {
    final run = _lifecycleTail.then<T>((_) => action());
    _lifecycleTail = run.then<void>((_) {}, onError: (_, _) {});
    return run;
  }

  void _enqueueLifecycleDetached(Future<void> Function() action) {
    unawaited(
      _enqueueLifecycle(action).then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          _log.severe('vault writer lifecycle operation failed', error, stackTrace);
        },
      ),
    );
  }

  Future<T> _enqueueStateMutation<T>(int generation, Future<T> Function() action) {
    final run = _mutationQueue.then((_) {
      if (_unbinding || _disposed || _bindGeneration != generation) {
        throw StateError('the vault was unbound or rebound while the operation was queued');
      }
      return action();
    });
    _mutationQueue = run.then((_) {}, onError: (_) {});
    return run;
  }

  // ------------------------------------------------------------ notifiers

  final StorageValue<SyncV3Status> status = StorageValue(SyncV3Status.unbound);

  /// Set when writer state is missing/unusable: the message names the
  /// explicit recovery action (a new device identity, never a silent
  /// continue of the old stream).
  final StorageValue<String?> recoveryError = StorageValue(null);

  /// Whether [recoveryError] specifically requires a new device identity.
  final StorageValue<bool> writerStateRecoveryRequired = StorageValue(false);

  /// True while crash-interrupted publications are being continued after a
  /// restart. A save is only ever reported complete after this returns to
  /// false and its outbox row is gone.
  final StorageValue<bool> recoveryPending = StorageValue(false);

  /// Cached positions claim history whose bytes are missing locally. While
  /// non-empty, the last complete page state and index are preserved rather
  /// than replaced with incomplete state.
  final StorageValue<List<String>> historyCoverageGap = StorageValue(const []);

  /// Failures of the last sync round (never a data mutation).
  final StorageValue<List<String>> lastFailures = StorageValue(const []);

  /// Blob references whose objects have not arrived yet: a waiting state
  /// (content-addressed-blobs-v1 §5), re-requested on every round.
  final StorageValue<List<BlobReference>> waitingBlobs = StorageValue(const []);

  final StorageValue<List<FieldConflict>> fieldConflicts = StorageValue(const []);
  final StorageValue<List<StructuralConflict>> structuralConflicts = StorageValue(const []);
  final StorageValue<List<IdentityConflict>> identityConflicts = StorageValue(const []);

  /// Bumped whenever the page catalog or materialized content changes.
  final StorageValue<int> pagesVersion = StorageValue(0);

  final StreamController<SyncV3Round> _rounds = StreamController<SyncV3Round>.broadcast();
  Stream<SyncV3Round> get rounds => _rounds.stream;

  // ------------------------------------------------------------------- api

  /// Completes when the current bind finished (ready or error). Page loading
  /// awaits this so recovery and journal materialization are complete.
  Future<void> get ready {
    final completer = _readyCompleter;
    if (completer != null) return completer.future;
    return Future.value();
  }

  MergeState get mergeState => _state;

  WriterStateStore? get writerState => _store;

  StreamId? get ownStreamId => _streamId;

  bool get isBound => _store != null;

  /// Whether a sync round (including a coalesced follow-up) is in flight.
  bool get isSyncRoundRunning => _roundRunning;

  void init() {
    // The creation intent behind the welcome page: only a vault THIS
    // device just created (announced through vaultCreated) gets one. This
    // subscription is registered before any deferred-bootstrap listener so
    // the id is always recorded before the postponed bind re-runs.
    _vaultCreatedSignalSub = _vaultSystem.vaultCreated.listen((vault) {
      _createdVaultId = vault.id;
    });
    _vaultCreatedSub = _vaultSystem.vaultCreated.listen(_onVaultOpened);
    _vaultSystem.addVaultListener(_onCurrentVaultChanged);
    final current = _vaultSystem.openVault;
    if (current != null) {
      _onVaultOpened(current);
    }
  }

  StreamSubscription<VaultEntity>? _vaultCreatedSignalSub;

  /// Whether [vaultId] is a vault this device has just created: the explicit
  /// vaultCreated intent, never a heuristic over the number of pages.
  bool _isVaultCreation(String vaultId) => vaultCreatedOverride?.call(vaultId) ?? (_createdVaultId == vaultId);

  void _onCurrentVaultChanged() {
    final vault = _vaultSystem.openVault;
    if (vault == null) {
      _requestUnbind();
    } else if (_requestedVaultId != vault.id) {
      _requestBind(vault);
    }
  }

  void _onVaultOpened(VaultEntity vault) => _requestBind(vault);

  /// Target vault id requested by the latest open/bind intent. Updated
  /// synchronously at request time rather than derived from [_vault], which
  /// lags until teardown and bind actions run on [_lifecycleTail].
  String? _requestedVaultId;

  /// Set while a creation-time bind waits for the vaultCreated event (the
  /// owner bootstrap establishes the identity this bind needs).
  String? _awaitingBootstrapVaultId;
  StreamSubscription<VaultEntity>? _deferredBootstrapSub;
  _BindRequest? _latestBindRequest;

  // ------------------------------------------------------- lifecycle queue

  void _invalidatePendingBind() {
    final pending = _latestBindRequest;
    if (pending != null) pending.superseded = true;
    _latestBindRequest = null;
    _awaitingBootstrapVaultId = null;
  }

  void _requestUnbind() {
    if (_disposed) return;
    _requestedVaultId = null;
    _invalidatePendingBind();
    // Release anyone awaiting [ready] (e.g. a page load racing the close).
    // Teardown never touches _readyCompleter afterwards, so a newer request
    // installed before the queued teardown runs cannot be cleared by it.
    final pending = _readyCompleter;
    _readyCompleter = null;
    if (pending != null && !pending.isCompleted) pending.complete();
    _enqueueLifecycleDetached(_unbindSerialized);
  }

  void _requestBind(VaultEntity vault) {
    if (_disposed) return;
    _requestedVaultId = vault.id;
    if (_awaitingBootstrapVaultId == vault.id || _latestBindRequest?.vault.id == vault.id) return;
    _invalidatePendingBind();
    // Publish the new completer synchronously before queueing the bind so an
    // immediate `writer.ready` read never falls back to `Future.value()`.
    final previous = _readyCompleter;
    final completer = Completer<void>();
    final request = _BindRequest(vault: vault, completer: completer);
    _latestBindRequest = request;
    _readyCompleter = completer;
    if (previous != null && !previous.isCompleted) previous.complete();
    _enqueueLifecycleDetached(() => _bindSerialized(request));
  }

  void _requestDeferredRebind(VaultEntity created, _BindRequest deferredRequest) {
    if (_disposed || deferredRequest.superseded || _awaitingBootstrapVaultId != created.id) return;
    _awaitingBootstrapVaultId = null;
    deferredRequest.superseded = true;
    final next = _BindRequest(vault: created, completer: deferredRequest.completer);
    _latestBindRequest = next;
    _requestedVaultId = created.id;
    _readyCompleter = next.completer;
    _enqueueLifecycleDetached(() => _bindSerialized(next));
  }

  bool _isBindActive(_BindRequest request) => !request.superseded && !_disposed;

  // ------------------------------------------------------------------ bind

  Future<void> _bindSerialized(_BindRequest request, {bool forceCreateWriterState = false}) async {
    final vault = request.vault;
    var deferred = false;
    try {
      if (!_isBindActive(request)) return;
      await _unbindSerialized();
      if (!_isBindActive(request)) return;
      _vault = vault;
      _vaultRoot = vault.rootPath;
      _syncRoot = p.join(vault.rootPath, '.sync');
      status.value = SyncV3Status.initializing;
      recoveryError.value = null;
      writerStateRecoveryRequired.value = false;
      try {
        await _bindLocked(vault, forceCreateWriterState: forceCreateWriterState, isCurrent: () => _isBindActive(request));
        if (!_isBindActive(request)) throw const _BindSupersededException();
        status.value = SyncV3Status.ready;
        // One round right away: picks up anything delivered while we were down.
        unawaited(runSyncRound());
      } on _SyncVaultNotBootstrappedYet {
        // Vault creation announces currentVault before the owner bootstrap
        // establishes the local identity. Wait for the bootstrap to finish
        // (vaultCreated) and bind then, reusing this completer so [ready]
        // still means "storage initialized". Close/switch/dispose completes it.
        if (!_isBindActive(request)) return;
        final previousSub = _deferredBootstrapSub;
        _deferredBootstrapSub = _vaultSystem.vaultCreated.listen((created) {
          if (created.id != vault.id) return;
          _requestDeferredRebind(created, request);
        });
        if (previousSub != null) await previousSub.cancel();
        if (!_isBindActive(request)) {
          final sub = _deferredBootstrapSub;
          _deferredBootstrapSub = null;
          await sub?.cancel();
          return;
        }
        _log.fine('vault ${vault.id} announced before owner bootstrap; deferring the storage bind');
        deferred = true;
        _awaitingBootstrapVaultId = vault.id;
      } on _BindSupersededException {
        await _cleanupFailedBind();
        if (!_disposed) status.value = SyncV3Status.unbound;
      } on WriterStateLostException catch (error) {
        await _cleanupFailedBind();
        if (!_isBindActive(request)) return;
        _log.warning('writer state is not usable for vault ${vault.rootPath}: $error');
        status.value = SyncV3Status.error;
        writerStateRecoveryRequired.value = true;
        recoveryError.value =
            'The local writer state (${WriterStateStore.stateFilePathFor(vault.rootPath)}) is ${error.reason}. '
            'The old sync stream can never be continued from recreated state. Use "Start a new device identity" to register a new device and begin a new stream from seq 1; your saved history stays intact.';
      } on Object catch (error, stackTrace) {
        await _cleanupFailedBind();
        if (!_isBindActive(request)) return;
        _log.severe('failed to bind the sync v3 runtime for ${vault.rootPath}', error, stackTrace);
        status.value = SyncV3Status.error;
        writerStateRecoveryRequired.value = false;
        recoveryError.value = 'Failed to initialize local storage: $error';
      }
    } finally {
      if (!deferred) {
        if (identical(_latestBindRequest, request)) _latestBindRequest = null;
        if (!request.completer.isCompleted) request.completer.complete();
      }
    }
  }

  Future<void> _ensureIndexBound(String vaultRoot) async {
    if (!_index.isBound) {
      await _index.ready;
    }
    if (!_index.isBound) {
      await _index.openForVault(vaultRoot);
    }
    if (!_index.isBound) {
      throw StateError(_index.storageIndexError ?? 'the derived index is not bound to the vault');
    }
  }

  Future<void> _bindLocked(VaultEntity vault, {required bool forceCreateWriterState, required bool Function() isCurrent}) async {
    void ensureCurrent() {
      if (!isCurrent()) throw const _BindSupersededException();
    }

    final vaultRoot = vault.rootPath;
    final syncRoot = _syncRoot!;
    ensureCurrent();
    await _ensureIndexBound(vaultRoot);
    ensureCurrent();

    // Identity FIRST: the stream is (userId, deviceId) and the signing key is
    // the vault-scoped user identity key (devices carry no key material).
    // During vault CREATION currentVault is announced before the owner
    // bootstrap establishes the identity — that bind defers to vaultCreated
    // instead of failing (see [_SyncVaultNotBootstrappedYet]).
    final user = _userService.currentIdentity ?? await _userService.loadIdentity(vaultRoot);
    final device = _deviceService.currentDevice;
    if (user == null || device == null) {
      final onboarded = await File(p.join(syncRoot, 'users.json')).exists();
      if (!onboarded) {
        throw const _SyncVaultNotBootstrappedYet();
      }
      throw StateError('no local user/device identity for the open vault; open the vault through the normal flow first');
    }
    _ownPublicKey = user.publicKey;
    _privateKey = await _userService.identityPrivateKeyFor(vault.id, user.userId);

    // Startup sweep: only leftover publisher temp artifacts may be removed.
    await SyncV3Watcher.sweepPublisherTempArtifacts(syncRoot, onError: (path, error) => _log.warning('failed to sweep publisher temp artifact $path', error));

    // Writer state: open, create for a genuinely fresh vault (or the explicit
    // recovery), or stop with an explicit recovery surface. NEVER silently
    // recreate over existing state.
    ensureCurrent();
    final statePath = WriterStateStore.stateFilePathFor(vaultRoot);
    var freshWriterState = false;
    if (forceCreateWriterState) {
      _store = WriterStateStore.create(stateFilePath: statePath, deviceId: device.uuid, userId: user.userId, activeSegmentId: 'seg-0001');
    } else {
      try {
        _store = WriterStateStore.open(statePath);
      } on WriterStateMissingException catch (error) {
        // Fresh vs lost (§10): the device may create writer state only when
        // it has NEVER published — a missing database next to an existing
        // own stream directory means irreplaceable state was lost and the
        // old stream can never be continued. A joined device (registries
        // already exist, no own stream yet) legitimately starts its first
        // stream here.
        final ownStreamDir = Directory(p.join(syncRoot, syncStreamsDirName, StreamId(user.userId, device.uuid).canonical));
        final publishedBefore = await ownStreamDir.exists() && !(await ownStreamDir.list().isEmpty);
        if (publishedBefore) {
          throw WriterStateLostException('missing although this device has published history (${error.message})');
        }
        _store = WriterStateStore.create(stateFilePath: statePath, deviceId: device.uuid, userId: user.userId, activeSegmentId: 'seg-0001');
        freshWriterState = true;
      } on WriterStateUnusableException catch (error) {
        throw WriterStateLostException('unusable (${error.message})');
      }
    }
    final store = _store!;
    final identity = store.identity;
    _streamId = StreamId(identity.userId, identity.deviceId);

    _blobStore = BlobStore(syncRoot: syncRoot);
    _registriesProvider = await _createRegistriesProvider(syncRoot, user);

    // Complete an interrupted rotation before the local journal load: a
    // sealed twin left by a crash between sealing and writer-state advance
    // would otherwise look like overlapping active/sealed history.
    await _sweepOwnSealedTwin(store);
    ensureCurrent();

    _causalHistory = JournalCausalHistory(
      syncRoot: syncRoot,
      ownStreamId: _streamId!,
      ownPublicKey: _ownPublicKey!,
      crypto: _crypto,
      registries: _registriesProvider,
      loader: _segmentFileBytesLoader,
    );
    _pipeline = _registriesProvider == null
        ? null
        : SyncPipeline(
            crypto: _crypto,
            transport: _transportFactory(syncRoot),
            ownStreamId: _streamId!,
            registriesProvider: _registriesProvider,
            blobStore: _blobStore,
            historyResolver: _applyHistoryDependency,
          );

    // Seed the cached verification positions (rollback/fork protection).
    _tracker = await _seedTrackerFromIndex();
    // A valid cache needs only an incremental catch-up. Otherwise replay the
    // full verified journal; cached positions still guard against rollback.
    final warm = await _tryWarmRestore(syncRoot, store, _streamId!);
    ensureCurrent();
    _stateIsWarm = warm != null;
    RebuildResult rebuild;
    if (warm != null) {
      _state = warm.state;
      _tracker = warm.tracker;
      rebuild = RebuildResult(state: _state, tracker: _tracker, applied: 0, pending: const [], rejections: warm.notes);
      for (final note in warm.notes) {
        _log.fine('warm restore: $note');
      }
      _log.fine('warm restart: restored the compact merge-state cache; verified only the cached heads and newer bytes');
    } else {
      final segments = await _loadLocalVerifiedSegments(syncRoot, store, _streamId!);
      rebuild = SyncStateRebuilder(engine: _engine).materialize(segments, tracker: _tracker);
      _state = rebuild.state;
      _tracker = rebuild.tracker;
    }
    for (final rejection in rebuild.rejections) {
      _log.warning('journal rebuild rejection: $rejection');
    }
    if (rebuild.pending.isNotEmpty) {
      _log.warning('journal rebuild held ${rebuild.pending.length} transaction(s) pending missing causality; they retry when the parents arrive');
    }
    // Coverage gaps: the rebuilder reports gaps against the cached remote
    // positions; the OWN stream is checked against the durable writer-state
    // head the same way (a rotated sealed segment may be missing from the
    // local mirror while the outbox head already advanced past it).
    _coverageGaps = [...rebuild.coverageGaps, ..._coverageGapsOf(_state, _tracker, ownLastSeq: store.ownHead.lastSeq).where((gap) => gap.streamId == _streamId)];
    historyCoverageGap.value = [for (final gap in _coverageGaps) gap.toString()];
    if (_coverageGaps.isNotEmpty) {
      _preservedState = await _index.loadMergeStateCache();
    }
    if (_coverageGaps.isNotEmpty) {
      _log.warning(
        'journal coverage gap after materialization: ${_coverageGaps.join('; ')}. '
        'Last complete page state and index are preserved; the gap clears when the missing bytes arrive',
      );
    }

    // Restore durable unsaved branches for the editor recovery path.
    final loaded = store.loadBranches();
    restoredBranches = {for (final record in loaded.records) record.branchId: record};
    restoredBranchFailures = loaded.failures;
    for (final failure in loaded.failures) {
      _log.severe('durable branch ${failure.branchId} failed to decode; its rows are preserved in writer state', failure.error, failure.stackTrace);
    }

    // Continue crash-interrupted publications from their exact durable stage.
    final pending = store.pendingPublications();
    recoveryPending.value = pending.isNotEmpty;
    for (final publication in pending) {
      ensureCurrent();
      await _continuePublication(store, publication);
    }
    recoveryPending.value = false;

    // Seal an overgrown active segment from a previous run before the
    // derived-state rebuild (the sealed file joins the local journal load
    // for peers at the next delivery).
    ensureCurrent();
    await _rotateActiveSegmentIfNeeded(store);
    ensureCurrent();

    // Pages are materialized from merge-state. The cold path also rebuilds
    // the index/cache; the warm path keeps the validated rows and applies
    // only the transactions caught up during this bind. With a coverage gap
    // the state is INCOMPLETE: replacing the last complete page state now
    // would silently discard content, so derived-state refreshes wait until
    // the missing bytes arrive.
    if (_coverageGaps.isEmpty) {
      await _refreshDerivedState(fullIndexRebuild: warm == null, incrementalTransactions: warm?.applied ?? const []);
    } else {
      _refreshConflictNotifiers();
    }

    // Only the device that created the vault writes a welcome page. The
    // explicit creation intent prevents joined or recovered devices from
    // duplicating the page already present in the journal.
    if (freshWriterState && _isVaultCreation(vault.id) && ProjectionRebuilder().pageRoots(_state).isEmpty) {
      ensureCurrent();
      _createdVaultId = null;
      await _createWelcomePage(ensureCurrent);
    }

    ensureCurrent();
    _journalEventsSub = _index.journalEvents.listen(_onJournalEvent);
  }

  bool _disposed = false;

  /// Serialized teardown called directly from inside a `_lifecycleTail`
  /// action; never enqueues onto `_lifecycleTail` itself.
  Future<void> _unbindSerialized() async {
    _unbinding = true;
    try {
      await _quiesceMutations();
      _closeRuntimeAndStore();
      _vaultRoot = null;
      _syncRoot = null;
      _vault = null;
      _resetPartialDerivedState();
      if (!_disposed) {
        status.value = SyncV3Status.unbound;
        recoveryError.value = null;
        writerStateRecoveryRequired.value = false;
        recoveryPending.value = false;
        lastFailures.value = const [];
        waitingBlobs.value = const [];
        historyCoverageGap.value = const [];
        _refreshConflictNotifiers();
      }
    } finally {
      _unbinding = false;
    }
  }

  /// Releases a partially initialized binding after a bind error while
  /// keeping vault/root and recovery diagnostics for [recoverLostWriterState].
  /// Runs only inside the serialized lifecycle sequence.
  Future<void> _cleanupFailedBind() async {
    _unbinding = true;
    try {
      await _quiesceMutations();
      final store = _store;
      var outboxPending = recoveryPending.value;
      if (store != null) {
        try {
          outboxPending = store.pendingPublications().isNotEmpty;
        } on Object {
          // Preserve the last known outbox flag if the store cannot be queried.
        }
      }
      _closeRuntimeAndStore();
      _resetPartialDerivedState();
      if (!_disposed) {
        recoveryPending.value = outboxPending;
        historyCoverageGap.value = const [];
        waitingBlobs.value = const [];
        _refreshConflictNotifiers();
        pagesVersion.value++;
      }
    } finally {
      _unbinding = false;
    }
  }

  void _resetPartialDerivedState() {
    _state = MergeState();
    _preservedState = null;
    _stateIsWarm = false;
    _tracker = StreamPositionTracker();
    restoredBranches = {};
    restoredBranchFailures = [];
    _coverageGaps = const [];
  }

  /// Invalidates mutations not yet started and waits for an in-flight save
  /// or sync round to finish before its store or runtime fields are released.
  /// Deferred and journal subscriptions are cancelled before queueing awaits.
  Future<void> _quiesceMutations() async {
    _bindGeneration++;
    _roundFollowUp = false;
    _syncDebounceTimer?.cancel();
    _syncDebounceTimer = null;
    await _deferredBootstrapSub?.cancel();
    _deferredBootstrapSub = null;
    _awaitingBootstrapVaultId = null;
    await _journalEventsSub?.cancel();
    _journalEventsSub = null;
    await _mutationQueue;
  }

  void _closeRuntimeAndStore() {
    _pipeline = null;
    _causalHistory = null;
    _blobStore = null;
    _registriesProvider = null;
    final store = _store;
    _store = null;
    store?.close();
    _streamId = null;
    _privateKey = null;
    _ownPublicKey = null;
  }

  Future<FileSyncRegistriesProvider?> _createRegistriesProvider(String syncRoot, user) async {
    // The pinned owner key is local trust state; ownerUserId is read from the
    // (then fully verified) user registry.
    final pinned = await _trustStore.pinnedKeys(_vaultRoot!);
    final trusted = pinned[kVaultOwnerKeyId];
    if (trusted == null) {
      lastFailures.value = const ['no pinned owner key for this vault; sync rounds fail closed until the vault is onboarded/joined'];
      return null;
    }
    final usersFile = File(p.join(syncRoot, 'users.json'));
    if (!await usersFile.exists()) {
      lastFailures.value = const ['users.json is missing; sync rounds fail closed until the vault is onboarded'];
      return null;
    }
    try {
      final registry = UserRegistry.fromWireMap(Map<String, dynamic>.from(canonical.canonicalJson.decode(await usersFile.readAsBytes()) as Map));
      if (registry.usersById[registry.ownerUserId]?.publicKey != trusted) {
        lastFailures.value = const ['the pinned owner key does not belong to the users.json owner record; refusing to authorize sync'];
        return null;
      }
      return FileSyncRegistriesProvider(localSyncRoot: syncRoot, ownerUserId: registry.ownerUserId, trustedOwnerKey: trusted, crypto: _crypto);
    } on Object catch (error) {
      lastFailures.value = ['users.json could not be read for authorization setup: $error'];
      return null;
    }
  }

  Future<StreamPositionTracker> _seedTrackerFromIndex() async {
    final tracker = StreamPositionTracker();
    if (!_index.isBound) {
      await _index.ready;
    }
    if (!_index.isBound) return tracker;
    try {
      final rows = await _index.positions();
      for (final row in rows) {
        final stream = StreamId.parse(row.streamId);
        tracker.advanceTo(
          stream,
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
          tracker.suspend(stream);
        }
      }
    } on Object catch (error) {
      _log.warning('cached stream positions could not be restored from the index: $error');
    }
    return tracker;
  }

  /// Discovers every stream directory of the LOCAL `.sync` mirror, verifies
  /// every segment file, and repairs the own active segment from the durable
  /// outbox when it is torn or stale (§9.1).
  Future<Map<StreamId, List<VerifiedSegment>>> _loadLocalVerifiedSegments(String syncRoot, WriterStateStore store, StreamId ownStreamId) async {
    final result = <StreamId, List<VerifiedSegment>>{};
    final streamsRoot = Directory(p.join(syncRoot, syncStreamsDirName));
    if (!await streamsRoot.exists()) return result;

    VerifiedRegistries? registries;
    try {
      registries = await _registriesProvider?.currentRegistries();
    } on Object catch (error) {
      _log.warning('registries unavailable during local journal load: $error');
    }

    await for (final entity in streamsRoot.list()) {
      if (entity is! Directory) continue;
      final StreamId stream;
      try {
        stream = StreamId.parse(p.basename(entity.path));
      } on SyncIdentityException {
        _log.warning('ignoring non-stream directory ${entity.path} in the sync area');
        continue;
      }
      final key = stream == ownStreamId ? _ownPublicKey : registries?.keyForActiveStream(stream);
      if (key == null) {
        _log.warning('stream ${stream.canonical} has no authorized key in the accepted registries; its files stay unapplied');
        continue;
      }
      final files = await _discoverSegmentFiles(entity);
      final verified = await _readVerifiedSegments(streamDir: entity, stream: stream, publicKey: key, files: files, store: store);
      if (verified.isNotEmpty) {
        result[stream] = verified;
      }
    }
    return result;
  }

  /// Classifies the `.jsonl` files of one stream directory (names only —
  /// never reads bytes).
  Future<List<DiscoveredSegmentFile>> _discoverSegmentFiles(Directory streamDir) async {
    final files = <DiscoveredSegmentFile>[];
    await for (final file in streamDir.list()) {
      if (file is! File || !file.path.endsWith('.jsonl')) continue;
      final discovered = const SyncDiscovery().classifyFile(p.basename(file.path));
      if (discovered != null) {
        files.add(discovered);
      }
    }
    return files;
  }

  /// Reads and standalone-verifies exactly [files] of one stream directory.
  /// The own torn active segment is repaired from the durable outbox and
  /// re-read (reseal-and-republish, never a patch in place).
  Future<List<VerifiedSegment>> _readVerifiedSegments({
    required Directory streamDir,
    required StreamId stream,
    required String publicKey,
    required List<DiscoveredSegmentFile> files,
    required WriterStateStore store,
  }) async {
    const codec = SegmentCodec();
    final verified = <VerifiedSegment>[];
    for (final discovered in files) {
      final path = p.join(streamDir.path, discovered.fileName);
      final List<int> bytes;
      try {
        bytes = await _segmentFileBytesLoader(path);
      } on Object catch (error) {
        _log.warning('segment $path could not be read: $error');
        continue;
      }
      final read = await codec.readAndVerify(
        bytes,
        SegmentReadRequest(streamId: stream, segmentId: discovered.segmentId, publicKeyBase64Url: publicKey, sealedFile: !discovered.isActive),
        _crypto,
      );
      switch (read) {
        case SegmentReadValid(:final segment):
          verified.add(segment);
        case SegmentReadInvalid(:final rejection):
          if (stream == _streamId && discovered.isActive) {
            // The own active file may be torn by a crash. The durable
            // outbox is the authority: reseal the exact prefix and
            // republish (never patch in place).
            _log.warning('own active segment $path failed verification ($rejection); republishing from the durable outbox');
            try {
              final republished = await OwnerJournalWriter(
                store: store,
                crypto: _crypto,
                privateKeyBase64Url: _privateKey!,
                streamId: stream,
              ).resealAndPublish(publisher: _segmentPublisher);
              final reread = await codec.readAndVerify(
                republished.bytes,
                SegmentReadRequest(streamId: stream, segmentId: store.ownHead.activeSegmentId, publicKeyBase64Url: publicKey, sealedFile: false),
                _crypto,
              );
              switch (reread) {
                case SegmentReadValid(:final segment):
                  verified.add(segment);
                case SegmentReadInvalid(:final rejection):
                  _log.severe('resealed own active segment still rejected: $rejection');
              }
            } on Object catch (error, stackTrace) {
              _log.severe('failed to republish the own active segment from the outbox', error, stackTrace);
            }
          } else {
            _log.warning('segment $path rejected: $rejection');
          }
      }
    }
    return verified;
  }

  // ---------------------------------------------------- warm restart (§11)

  /// The cached-head position of the OWN stream derived from the durable
  /// writer state (the pipeline never syncs the own stream, so the position
  /// table may not carry it). `null` when nothing is published in the
  /// current active segment yet (a fresh rotation) — then the own stream is
  /// verified through the full read like a new stream.
  StreamHeadPosition? _ownHeadPosition(WriterStateStore store) {
    final head = store.ownHead;
    final contentHash = head.activeContentHash;
    if (head.lastSeq == 0 || contentHash == null) {
      return null;
    }
    return StreamHeadPosition(
      lastVerifiedSeq: head.lastSeq,
      segmentId: head.activeSegmentId,
      firstSeq: head.activeFirstSeq,
      contentHash: contentHash,
      coveredBytes: head.activeCoveredBytes,
      isActive: true,
    );
  }

  /// Restores a cache only when its schema, positions and head bytes verify.
  /// Then applies segments at/above the cached frontiers. Any inconsistency
  /// returns null and falls back to full verified replay.
  Future<_WarmRestoreResult?> _tryWarmRestore(String syncRoot, WriterStateStore store, StreamId ownStreamId) async {
    final MergeState? cachedState = await _index.loadMergeStateCache();
    if (cachedState == null) {
      return null;
    }
    for (final entry in _tracker.positions.entries) {
      cachedState.restoreStreamHead(entry.key, entry.value.lastVerifiedSeq);
    }
    if (store.ownHead.lastSeq > 0 && _tracker.positionOf(ownStreamId) == null) {
      _log.info('the warm cache has no verified position for the own stream; fully materializing');
      return null;
    }
    // Schema gate: state merged under different rules is a defect signal,
    // never a mergeable difference (§6).
    if (!jsonDeepEquals(cachedState.schemasSnapshot(), MergeState().schemasSnapshot())) {
      _log.info('the merge-state cache was built under different merge schemas; fully materializing from the journal');
      return null;
    }
    // Consistency gate: the cached state must cover every cached position
    // (and the durable own head) contiguously from seq 1 — positions newer
    // than state are never trusted.
    if (_coverageGapsOf(cachedState, _tracker, ownLastSeq: store.ownHead.lastSeq, warm: true).isNotEmpty) {
      _log.info('the merge-state cache does not cover the cached verification positions/own head; fully materializing from the journal');
      return null;
    }

    final streamsRoot = Directory(p.join(syncRoot, syncStreamsDirName));
    final notes = <String>[];
    final warmSegments = <StreamId, List<VerifiedSegment>>{};
    final applied = <SyncTransaction>[];
    if (await streamsRoot.exists()) {
      VerifiedRegistries? registries;
      try {
        registries = await _registriesProvider?.currentRegistries();
      } on Object catch (error) {
        _log.warning('registries unavailable during the warm restore: $error');
      }

      final suspendedBefore = _tracker.snapshotSuspensions();
      final entities = <Directory>[];
      await for (final entity in streamsRoot.list()) {
        if (entity is Directory) {
          entities.add(entity);
        }
      }
      entities.sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
      for (final entity in entities) {
        final StreamId stream;
        try {
          stream = StreamId.parse(p.basename(entity.path));
        } on SyncIdentityException {
          _log.warning('ignoring non-stream directory ${entity.path} in the sync area');
          continue;
        }
        if (_tracker.isSuspended(stream)) {
          continue; // suspended streams accept nothing until a reset (§10)
        }
        final cachedPos = _tracker.positionOf(stream) ?? (stream == ownStreamId ? _ownHeadPosition(store) : null);
        final key = stream == ownStreamId ? _ownPublicKey : registries?.keyForActiveStream(stream);
        if (key == null) {
          if (cachedPos != null) {
            // A cached frontier we cannot re-verify from bytes: fail closed.
            _log.info('stream ${stream.canonical} has no authorized key; its cached frontier cannot be verified; fully materializing');
            return null;
          }
          _log.warning('stream ${stream.canonical} has no authorized key in the accepted registries; its files stay unapplied');
          continue;
        }
        final files = await _discoverSegmentFiles(entity);
        // The SAME cached-frontier filter the ordinary sync round uses:
        // only the cached head's segment (any role: growth, spanning
        // finalization, rotation twin) and segments AFTER it carry anything
        // that could change the outcome; sealed history below the cached
        // head is never read.
        final toRead = filterSegmentsAtOrAboveFrontier(files, cachedPos);
        if (cachedPos != null && toRead.isEmpty) {
          // The cached head bytes are not in the local mirror (partial
          // delivery): fail closed to the full path, which reports the
          // coverage gap and preserves the last complete page state.
          _log.info('the cached head segment ${cachedPos.segmentId} of ${stream.canonical} is absent from the local mirror; fully materializing');
          return null;
        }
        final verified = await _readVerifiedSegments(streamDir: entity, stream: stream, publicKey: key, files: toRead, store: store);
        if (cachedPos != null && verified.isEmpty) {
          // The cached head failed verification and (for the own stream)
          // could not be repaired: nothing trustworthy to classify against.
          _log.info('the cached head bytes of ${stream.canonical} failed verification; fully materializing');
          return null;
        }
        if (verified.isEmpty) {
          continue;
        }
        // The warm path trusts the cache ONLY while the delivered bytes at/
        // above the frontier verify cleanly: a delivery that tops out BELOW
        // the cached frontier (a partial/stale redelivery of the head's own
        // segment) means the cached head bytes are not in the mirror — fail
        // closed to the full path, which reports the coverage gap and keeps
        // the last complete page state. A fork invalidates the cache the same
        // way; a gap strictly above the frontier is ordinary fetchable tail.
        final outcome = const VerifiedStreamReader().evaluate(stream, cachedPos, verified);
        switch (outcome) {
          case VerifiedStreamAdvanced(:final newTransactions):
            warmSegments[stream] = verified;
            applied.addAll(newTransactions);
          case VerifiedStreamDuplicate():
            warmSegments[stream] = verified;
          case VerifiedStreamGap(:final expectedSeq):
            if (cachedPos != null && expectedSeq <= cachedPos.lastVerifiedSeq) {
              return null;
            }
            notes.add('${stream.canonical}: fetchable gap above the cached frontier (expected seq $expectedSeq); the tail retries on delivery');
          case VerifiedStreamStale():
            _log.info('the delivery of ${stream.canonical} tops out below the cached frontier; fully materializing');
            return null;
          case VerifiedStreamFork():
          case VerifiedStreamInvalid():
            _log.info('the delivery of ${stream.canonical} contradicts the cached frontier; fully materializing');
            return null;
        }
      }

      for (final entry in _tracker.positions.entries) {
        cachedState.restoreStreamHead(entry.key, entry.value.lastVerifiedSeq);
      }
      for (final tx in applied) {
        final result = await _applyWithHistory(tx, cachedState);
        if (result.status != ApplyStatus.applied && result.status != ApplyStatus.alreadyApplied) {
          notes.add('${tx.txId.canonical}: ${result.status.name}${result.reason == null ? '' : ' (${result.reason})'}');
        }
      }
      if (warmSegments.isNotEmpty) {
        // ONE incremental pass over every warm stream: the same
        // VerifiedStreamReader + rebuilder the cold path and the live
        // pipeline use; positions advance only together with a fully
        // successful merge, forks suspend their stream, and already-applied
        // transactions (everything at/below a cached frontier) are
        // idempotent no-ops.
        final result = SyncStateRebuilder(engine: _engine).rebuild(warmSegments, into: cachedState, tracker: _tracker);
        for (final note in result.rejections) {
          notes.add(note);
        }
        if (result.pending.isNotEmpty) {
          notes.add('${result.pending.length} transaction(s) held pending missing causality; they retry on delivery');
        }
      }
      for (final stream in _tracker.snapshotSuspensions().where((s) => !suspendedBefore.contains(s))) {
        notes.add('${stream.canonical}: fork detected against the cached frontier; the stream is suspended and its contradicting bytes stay unapplied');
      }
    }

    // Final consistency gate after the incremental catch-up: the state must
    // still cover every position and the durable own head (it cannot regress —
    // the rebuilder never drops applied transactions — but a defensive check
    // keeps the warm path fail-closed by construction).
    if (_coverageGapsOf(cachedState, _tracker, ownLastSeq: store.ownHead.lastSeq, warm: true).isNotEmpty) {
      _log.info('the merge-state cache is inconsistent after the incremental catch-up; fully materializing from the journal');
      return null;
    }
    return _WarmRestoreResult(state: cachedState, tracker: _tracker, applied: applied, notes: notes);
  }

  // ------------------------------------------------- crash-recovery (§12)

  void _advanceOwnTracker(WriterStateStore store) {
    final position = _ownHeadPosition(store);
    if (position != null) {
      _tracker.advanceTo(_streamId!, position);
    }
  }

  /// Continues journal → merge/index → complete. Every stage is idempotent.
  Future<void> _continuePublication(WriterStateStore store, PendingPublication pending) async {
    final tx = _txCodec.decode(pending.txBytes);
    if (pending.stage.index < PublicationStage.journalPublished.index) {
      final republished = await OwnerJournalWriter(
        store: store,
        crypto: _crypto,
        privateKeyBase64Url: _privateKey!,
        streamId: _streamId!,
      ).resealAndPublish(publisher: _segmentPublisher);
      store.markJournalPublished(pending.seq, headContentHash: republished.contentHash, coveredBytes: republished.coveredBytes);
    }
    if (pending.stage.index < PublicationStage.mergeApplied.index) {
      final result = await _applyWithHistory(tx);
      switch (result.status) {
        case ApplyStatus.applied:
        case ApplyStatus.alreadyApplied:
          break;
        case ApplyStatus.pending:
        case ApplyStatus.unsupported:
        case ApplyStatus.rejected:
          throw SaveStageException('mergeApplied', '${result.status.name}: ${result.reason ?? 'unknown'} (own transaction ${tx.txId.canonical})');
      }
      _advanceOwnTracker(store);
      await _index.applyTransactions(state: _state, applied: [tx], positions: _trackerPositionRows());
      store.markMergeApplied(pending.seq);
    }
    store.markComplete(pending.seq);
  }

  Set<String> _affectedPages(SyncTransaction tx, Set<String> preMergeOwningPages) {
    final pages = <String>{...preMergeOwningPages};
    for (final change in tx.changes) {
      if (_isPageBlock(change.blockId)) pages.add(change.blockId);
      final pageId = owningPageId(_state, change.blockId);
      if (pageId != null) pages.add(pageId);
    }
    return pages;
  }

  bool _isPageBlock(String blockId) {
    final block = _state.blocks[blockId];
    if (block == null || block.type.headKeys.length != 1) return false;
    return block.type.versions[block.type.headKeys.single]?.value == 'page';
  }

  Set<String> _retiredPageIds() => _state.blocks.keys.where((id) => _isPageBlock(id) && _state.blocks[id]!.retired).toSet();

  // ------------------------------------------------------------ save (§12)

  Future<void> _applyHistoryDependency(MergeState state, ApplyResult pending) => _causalHistory!.ensure(state, pending);

  Future<ApplyResult> _applyWithHistory(SyncTransaction tx, [MergeState? state]) async {
    final target = state ?? _state;
    var result = _engine.apply(target, tx);
    for (var attempt = 0; attempt < 32 && result.status == ApplyStatus.pending && (result.missingTransactions.isNotEmpty || result.missingVersions.isNotEmpty); attempt++) {
      try {
        await _applyHistoryDependency(target, result);
      } on Object catch (error, stackTrace) {
        _log.warning('causal history is temporarily unavailable for ${tx.txId.canonical}; the transaction stays pending', error, stackTrace);
        return result;
      }
      result = _engine.apply(target, tx);
    }
    return result;
  }

  BlockSaveBase captureBase(String blockId) => BlockSaveBase.captureFrom(_state, blockId);

  MergeState get _readableState => _coverageGaps.isNotEmpty ? _preservedState ?? _state : _state;

  @override
  List<RebuiltPage> listPages() {
    final state = _readableState;
    final rebuilder = ProjectionRebuilder();
    return [for (final root in rebuilder.pageRoots(state)) rebuilder.rebuildPage(state, root)!];
  }

  @override
  RebuiltPage? readPage(String pageId) {
    final state = _readableState;
    final block = state.blocks[pageId];
    if (block == null || block.retired || block.identityConflicted || !_isPageBlock(pageId)) return null;
    return ProjectionRebuilder().rebuildPage(state, pageId);
  }

  /// Publishes validated changes through the durable stage chain. A failure
  /// after journal publication remains recovery-pending, never a clean save.
  /// [txId], when supplied, must equal the next own transaction identity.
  /// Saves and rounds are serialized; guards run when the save starts.
  bool get _canAcceptPublicSave => !_disposed && !_unbinding && status.value == SyncV3Status.ready;

  Future<SavePublication> publishSave({required List<TxChange> changes, required List<String> affectedBlockIds, List<RequiredBlob> requiredBlobs = const [], TransactionId? txId}) {
    if (!_canAcceptPublicSave) {
      return Future<SavePublication>.error(StateError('sync v3 runtime is not ready for saves (status: ${status.value.name})'));
    }
    final generation = _bindGeneration;
    return _enqueueStateMutation(generation, () {
      if (!_canAcceptPublicSave) {
        throw StateError('sync v3 runtime is no longer ready for saves');
      }
      return _publishSave(changes: changes, affectedBlockIds: affectedBlockIds, requiredBlobs: requiredBlobs, txId: txId);
    });
  }

  /// Internal publication used during bind (welcome page) when `status` is
  /// still initializing; never exposed through the public ready-only entry.
  Future<SavePublication> _publishInternalSave({required List<TxChange> changes, required List<String> affectedBlockIds, required void Function() checkCurrent}) {
    final generation = _bindGeneration;
    return _enqueueStateMutation(generation, () {
      checkCurrent();
      return _publishSave(changes: changes, affectedBlockIds: affectedBlockIds);
    });
  }

  Future<SavePublication> _publishSave({
    required List<TxChange> changes,
    required List<String> affectedBlockIds,
    List<RequiredBlob> requiredBlobs = const [],
    TransactionId? txId,
  }) async {
    final store = _store;
    final streamId = _streamId;
    final privateKey = _privateKey;
    final vaultRoot = _vaultRoot;
    if (store == null || streamId == null || privateKey == null || vaultRoot == null) {
      throw StateError('sync v3 runtime is not bound to a vault');
    }
    if (!_index.isBound) {
      await _index.ready;
    }
    if (!_index.isBound) {
      throw StateError(_index.storageIndexError ?? 'save refused because the derived index is not bound to the vault');
    }
    // Refuse new saves while history is incomplete, before advancing the
    // sequence or writing the outbox. Existing publications still recover.
    if (_coverageGaps.isNotEmpty) {
      throw StateError('save refused while a journal coverage gap is pending (${_coverageGaps.length} stream(s)); the missing history bytes must arrive first');
    }
    if (changes.isEmpty) {
      throw ArgumentError.value(changes, 'changes', 'a save publication must carry at least one change');
    }
    if (affectedBlockIds.isEmpty) {
      throw ArgumentError.value(affectedBlockIds, 'affectedBlockIds', 'the affected set of a save must not be empty');
    }
    validateSyncChangeSet(changes);

    final head = store.ownHead;
    final txKey = txId ?? TransactionId(streamId, head.lastSeq + 1);
    if (txKey.streamId != streamId || txKey.seq != head.lastSeq + 1) {
      throw WriterStateForkException('save planned for $txKey but the durable head is at seq ${head.lastSeq}; refusing to reuse or skip a sequence number');
    }
    // Causal parents (§3): the own predecessor plus every transaction that
    // contributed a base version of this save — a save built on state
    // received from another device carries that device as a causal parent,
    // which is what makes its base references provably causal at every
    // reader. Order is deterministic (canonical transaction-id sort).
    final parentSet = <TransactionId>{if (head.lastSeq > 0) TransactionId(streamId, head.lastSeq)};
    for (final change in changes) {
      final bases = switch (change) {
        FieldValueChange(:final base) => base,
        DeletePropertyChange(:final base) => base,
        PlacementChange(:final base) => base,
        DeleteBlocksChange(:final base) => base,
        _ => const <ValueVersionId>[],
      };
      for (final version in bases) {
        parentSet.add(version.transactionId);
      }
    }
    final parents = parentSet.toList()..sort();
    final tx = SyncTransaction(streamId: streamId, seq: txKey.seq, hlcKey: _hlc.now().toKey(), parents: parents, changes: changes);
    final exactBytes = _txCodec.encode(tx);

    // §12 step 1: durable outbox record + own head advance, one SQL
    // transaction. An identical retry returns the existing record.
    store.beginPublication(transaction: tx, exactBytes: exactBytes, affectedBlockIds: affectedBlockIds);
    try {
      // §12 step 2: required CAS objects BEFORE the journal entry. A
      // referencing transaction may never outrun its objects.
      final refs = BlobPublicationCoordinator.requiredOf(tx);
      final byIdentity = {for (final blob in requiredBlobs) blob.identityKey: blob};
      final toPublish = <RequiredBlob>[];
      final unpublished = <RequiredBlob>[];
      for (final ref in refs) {
        if (await _blobStore!.hasObject(ref.hash)) continue;
        final required = byIdentity[ref.identityKey];
        if (required == null) {
          unpublished.add(RequiredBlob(reference: ref, sourcePath: ''));
        } else {
          toPublish.add(required);
        }
      }
      await BlobPublicationCoordinator(store: _blobStore!).publishRequired(toPublish);
      if (unpublished.isNotEmpty) {
        throw BlobPublicationException(unpublished);
      }

      // §12 step 3: journal append + seal, atomically published.
      final journal = OwnerJournalWriter(store: store, crypto: _crypto, privateKeyBase64Url: privateKey, streamId: streamId);
      final published = await journal.appendAndPublish(tx, publisher: _segmentPublisher);
      store.markJournalPublished(tx.seq, headContentHash: published.contentHash, coveredBytes: published.coveredBytes);
      await _writeStateHint(store, streamId, published.fileHash);

      // Owning pages BEFORE the merge: a cross-page move must refresh the page
      // the block LEFT as well as the destination — after the merge the state
      // no longer names the source page. Captured here because the whole chain
      // is serialized on the mutation queue.
      final preMergeOwningPages = <String>{};
      for (final change in tx.changes) {
        if (!_state.blocks.containsKey(change.blockId)) continue;
        final pageId = owningPageId(_state, change.blockId);
        if (pageId != null) preMergeOwningPages.add(pageId);
      }

      // Merge and update affected index/cache rows before advancing the
      // recovery stage.
      final applyResult = await _applyWithHistory(tx);
      switch (applyResult.status) {
        case ApplyStatus.applied:
        case ApplyStatus.alreadyApplied:
          break;
        case ApplyStatus.pending:
        case ApplyStatus.unsupported:
        case ApplyStatus.rejected:
          throw SaveStageException('mergeApplied', '${applyResult.status.name}: ${applyResult.reason ?? 'unknown'}');
      }
      _advanceOwnTracker(store);
      await _index.applyTransactions(state: _state, applied: [tx], positions: _trackerPositionRows());
      store.markMergeApplied(tx.seq);

      final pages = _affectedPages(tx, preMergeOwningPages);
      store.markComplete(tx.seq);
      recoveryPending.value = false;

      // Derived state follows the authority (index/cache already updated
      // above in the merge/index stage).
      _refreshConflictNotifiers();
      pagesVersion.value++;
      final removedPages = {
        for (final id in pages)
          if (_state.blocks[id]?.retired ?? false) id,
      };
      _rounds.add(SyncV3Round(affectedPageIds: pages.difference(removedPages), removedPageIds: removedPages, remote: false));

      // Local performance policy: seal an overgrown active segment AFTER the
      // save is fully completed, so recovery never republishes into a new
      // segment context.
      await _rotateActiveSegmentIfNeeded(store);

      return SavePublication._(transaction: tx, affectedPageIds: pages.difference(removedPages), removedPageIds: removedPages, recoveryContinued: false);
    } on Object {
      // The durable outbox record stays: the next bind continues the exact
      // stage chain. The save is recovery pending, not lost and not clean.
      recoveryPending.value = store.pendingPublications().isNotEmpty;
      rethrow;
    }
  }

  Future<void> _writeStateHint(WriterStateStore store, StreamId streamId, String headHash) async {
    // state.json is a mutable discovery hint (sync-transactions-v3 §8): pure
    // optimization, never proof; readers never parse it back.
    try {
      final dir = Directory(p.join(_syncRoot!, syncStreamsDirName, streamId.canonical));
      await dir.create(recursive: true);
      final head = store.ownHead;
      final hint = <String, Object?>{'stream': streamId.canonical, 'lastSeq': head.lastSeq, 'headHash': headHash, 'headFile': activeSegmentFileName(head.activeSegmentId)};
      final file = File(p.join(dir.path, stateJsonFileName));
      await file.writeAsString(jsonEncode(hint), flush: true);
    } on Object catch (error) {
      // A missing hint only costs discovery speed.
      _log.fine('failed to write state.json hint: $error');
    }
  }

  // -------------------------------------------- segment rotation (plan §8)

  /// The next segment id in the `seg-NNNN` sequence of the local writer
  /// state.
  String _nextSegmentId(String segmentId) {
    final match = RegExp(r'^seg-(\d+)$').firstMatch(segmentId);
    if (match == null) {
      throw StateError('active segment id "$segmentId" is not a seg-NNNN id; cannot derive the next segment id');
    }
    final next = int.parse(match.group(1)!) + 1;
    return 'seg-${next.toString().padLeft(4, '0')}';
  }

  /// Completes an interrupted rotation when active and sealed twins contain
  /// the same verified bytes. Different or invalid bytes are left to the
  /// ordinary fork protection.
  Future<void> _sweepOwnSealedTwin(WriterStateStore store) async {
    final head = store.ownHead;
    if (head.lastSeq == 0) return;
    final streamDir = Directory(p.join(_syncRoot!, syncStreamsDirName, _streamId!.canonical));
    if (!await streamDir.exists()) return;
    final sealedFile = File(p.join(streamDir.path, sealedSegmentFileName(head.activeSegmentId)));
    final activeFile = File(p.join(streamDir.path, activeSegmentFileName(head.activeSegmentId)));
    if (!await sealedFile.exists() || !await activeFile.exists()) return;
    const codec = SegmentCodec();
    final sealedRead = await codec.readAndVerify(
      await sealedFile.readAsBytes(),
      SegmentReadRequest(streamId: _streamId!, segmentId: head.activeSegmentId, publicKeyBase64Url: _ownPublicKey!, sealedFile: true),
      _crypto,
    );
    final activeRead = await codec.readAndVerify(
      await activeFile.readAsBytes(),
      SegmentReadRequest(streamId: _streamId!, segmentId: head.activeSegmentId, publicKeyBase64Url: _ownPublicKey!, sealedFile: false),
      _crypto,
    );
    if (sealedRead is! SegmentReadValid || activeRead is! SegmentReadValid) {
      _log.warning('sealed/active twin of ${head.activeSegmentId} failed verification; leaving both files for the ordinary protections');
      return;
    }
    final sealed = sealedRead.segment;
    final active = activeRead.segment;
    final identical =
        sealed.contentHash == active.contentHash && sealed.firstSeq == active.firstSeq && sealed.lastSeq == active.lastSeq && sealed.coveredBytes == active.coveredBytes;
    if (!identical) {
      _log.warning('sealed/active twin of ${head.activeSegmentId} carries DIFFERENT content; leaving both files — the fork/gap protections decide');
      return;
    }
    try {
      await activeFile.delete();
      _log.info('removed the superseded active twin of rotated segment ${head.activeSegmentId}');
    } on Object catch (error) {
      _log.warning('failed to remove the superseded active twin ${activeFile.path}', error);
      return;
    }
    if (store.ownHead.activeSegmentId == head.activeSegmentId) {
      // The rotation crashed before writer state advanced: complete it now.
      store.updateActiveSegment(segmentId: _nextSegmentId(head.activeSegmentId), firstSeq: head.lastSeq + 1);
      _log.info('completed the interrupted rotation of ${head.activeSegmentId} at bind');
    }
  }

  /// Publishes the active bytes as sealed without re-signing, removes the
  /// active twin and advances writer state. Rotation is forbidden while a
  /// publication has not reached the journal.
  Future<SegmentPublication?> _sealActiveSegment(WriterStateStore store) async {
    final head = store.ownHead;
    if (head.lastSeq == 0) return null;
    final streamId = _streamId!;
    final journal = OwnerJournalWriter(store: store, crypto: _crypto, privateKeyBase64Url: _privateKey!, streamId: streamId);
    final sealed = await journal.finalizeAndPublish(publisher: _segmentPublisher);
    final activePath = activeSegmentPath(_syncRoot!, streamId, head.activeSegmentId);
    try {
      final activeFile = File(activePath);
      if (await activeFile.exists()) {
        await activeFile.delete();
      }
    } on Object catch (error) {
      // The sealed copy is authoritative; a lingering twin is swept at the
      // next bind (and read-side duplicate handling tolerates it), but peers
      // would see an active conflict, so this is reported loudly.
      _log.severe('sealed segment ${head.activeSegmentId} but failed to remove the superseded active copy $activePath', error);
    }
    final nextId = _nextSegmentId(head.activeSegmentId);
    store.updateActiveSegment(segmentId: nextId, firstSeq: head.lastSeq + 1);
    _log.info('sealed active segment ${head.activeSegmentId} -> new active $nextId (through seq ${head.lastSeq} at ${sealed.coveredBytes} covered bytes)');
    return sealed;
  }

  /// Size-policy rotation: seal the active segment once it reaches the local
  /// threshold so a save never re-signs an unbounded file (the measured
  /// quadratic cost of an ever-growing active segment).
  Future<void> _rotateActiveSegmentIfNeeded(WriterStateStore store) async {
    final head = store.ownHead;
    if (head.lastSeq == 0 || head.activeCoveredBytes < _activeSegmentRotationThreshold) return;
    await _sealActiveSegment(store);
  }

  // ------------------------------------------------------- welcome / pages

  Future<void> _createWelcomePage(void Function() checkCurrent) async {
    const welcomeText = 'Welcome to Noetec! This is your first note. Start typing to edit, or create new pages from the panel.';
    final pageId = _idService.generateId();
    final blockId = _idService.generateId();
    await _publishInternalSave(
      changes: [
        CreateBlockChange(blockId: pageId, type: 'page', parentId: null, orderKey: FractionalOrderKeys.first(), props: const {'title': 'welcome'}),
        CreateBlockChange(
          blockId: blockId,
          type: 'paragraph',
          parentId: pageId,
          orderKey: FractionalOrderKeys.first(),
          content: const [
            {'type': 'text', 'text': welcomeText},
          ],
        ),
      ],
      affectedBlockIds: [pageId, blockId],
      checkCurrent: checkCurrent,
    );
  }

  /// Creates a new page as one signed journal transaction (page root + one
  /// empty paragraph) and returns its identity and canonical document path.
  Future<({String pageId})> createPage({String? title}) async {
    final effectiveTitle = (title == null || title.trim().isEmpty) ? 'untitled' : title.trim();
    final pageId = _idService.generateId();
    final blockId = _idService.generateId();
    await publishSave(
      changes: [
        CreateBlockChange(blockId: pageId, type: 'page', parentId: null, orderKey: _nextRootOrderKey(), props: {'title': effectiveTitle}),
        CreateBlockChange(blockId: blockId, type: 'paragraph', parentId: pageId, orderKey: FractionalOrderKeys.first()),
      ],
      affectedBlockIds: [pageId, blockId],
    );
    return (pageId: pageId);
  }

  /// Renames a page by publishing a versioned change to the root block's
  /// `title` property. The stable page ID is unchanged.
  Future<String> renamePage(String pageId, String newTitle) async {
    final effectiveTitle = newTitle.trim();
    final base = captureBase(pageId);
    if (base.props['title'] == effectiveTitle) {
      return pageId;
    }
    final store = _store!;
    final txId = TransactionId(_streamId!, store.ownHead.lastSeq + 1);
    final changes = <TxChange>[
      FieldValueChange(
        blockId: pageId,
        field: 'props.title',
        base: base.baseFor('props.title'),
        version: ValueVersionId(txId, 0),
        value: effectiveTitle,
        policy: _state.schemas.policyFor('props.title').wireName,
      ),
    ];
    await publishSave(changes: changes, affectedBlockIds: [pageId]);
    return pageId;
  }

  String _nextRootOrderKey() {
    // Fresh pages append after every existing page root.
    final rebuilder = ProjectionRebuilder();
    final orders = <String>[];
    for (final root in rebuilder.pageRoots(_state)) {
      orders.add(_state.displayedPlacement(root)?.order ?? FractionalOrderKeys.first());
    }
    orders.sort(FractionalOrderKeys.compare);
    return FractionalOrderKeys.between(orders.isEmpty ? null : orders.last, null);
  }

  // ------------------------------------------------------------- conflicts

  void _refreshConflictNotifiers() {
    fieldConflicts.value = _state.fieldConflicts;
    structuralConflicts.value = _state.deriveStructuralConflicts();
    identityConflicts.value = _state.identityConflicts.values.toList()..sort((a, b) => a.key.compareTo(b.key));
  }

  /// Explicit user resolution of one value conflict (§5.1): the resolution
  /// is a separate transaction whose base covers EVERY resolved competing
  /// version; other devices accept it through the ordinary merge.
  Future<SavePublication> resolveFieldConflict(FieldConflict conflict, Object? value) async {
    final store = _store!;
    final txId = TransactionId(_streamId!, store.ownHead.lastSeq + 1);
    return publishSave(
      changes: [
        ResolveFieldChange(
          blockId: conflict.blockId,
          field: conflict.field,
          base: [for (final version in conflict.versions) version.version],
          version: ValueVersionId(txId, 0),
          value: value,
          policy: _state.schemas.policyFor(conflict.field).wireName,
        ),
      ],
      affectedBlockIds: [conflict.blockId],
    );
  }

  /// Explicit user resolution of one structural conflict (§7): either a
  /// resolved placement or an accepted deletion, with the base covering every
  /// resolved structural version.
  Future<SavePublication> resolveStructuralConflict(StructuralConflict conflict, {String? parentId, String? orderKey, bool acceptDelete = false}) async {
    final store = _store!;
    final txId = TransactionId(_streamId!, store.ownHead.lastSeq + 1);
    return publishSave(
      changes: [
        ResolveStructureChange(
          blockId: conflict.blockId,
          base: [for (final version in conflict.versions) ValueVersionId.parse(version)],
          version: ValueVersionId(txId, 0),
          parentId: parentId,
          orderKey: orderKey,
          acceptDelete: acceptDelete,
        ),
      ],
      affectedBlockIds: [conflict.blockId],
    );
  }

  // ------------------------------------------------------------ sync rounds

  void _onJournalEvent(SyncFileEvent event) {
    // Any journal-area event may mean new remote bytes; the round itself
    // decides (positions + verification) what actually applies. Redeliveries
    // of accepted content never even reach here (the watcher suppresses
    // them), and a round with nothing new is cheap. Events under the OWN
    // stream directory are ignored: the pipeline never syncs the own stream
    // (it skips it by ID), so a local save must not schedule a no-op round.
    final own = _streamId;
    if (own != null && _isOwnStreamEvent(event, own)) {
      return;
    }
    _syncDebounceTimer?.cancel();
    _syncDebounceTimer = Timer(syncDebounce, () {
      unawaited(runSyncRound());
    });
  }

  static bool _isOwnStreamEvent(SyncFileEvent event, StreamId ownStreamId) {
    final ownPrefix = '$syncStreamsDirName/${ownStreamId.canonical}/';
    return event.relativePath.startsWith(ownPrefix) || (event.previousPath?.startsWith(ownPrefix) ?? false);
  }

  /// Verifies and applies new remote transactions, then updates derived state
  /// and open clean pages. Rounds are serialized with saves; requests during
  /// a round return null and coalesce into one follow-up.
  Future<SyncRoundResult?> runSyncRound() async {
    if (_disposed || _unbinding || status.value != SyncV3Status.ready || _pipeline == null) return null;
    if (_roundRunning) {
      _roundFollowUp = true;
      return null;
    }
    _roundRunning = true;
    final generation = _bindGeneration;
    try {
      SyncRoundResult? result;
      do {
        _roundFollowUp = false;
        try {
          result = await _enqueueStateMutation(generation, _runSyncRoundOnce);
        } on Object {
          if (_bindGeneration != generation || _disposed) return null;
          rethrow;
        }
        if (_disposed || _bindGeneration != generation) return null;
      } while (_roundFollowUp && !_disposed && _bindGeneration == generation && status.value == SyncV3Status.ready && _pipeline != null);
      return result;
    } finally {
      _roundRunning = false;
    }
  }

  Future<SyncRoundResult?> _runSyncRoundOnce() async {
    // An in-flight round outlives dispose (the timer is cancelled, the
    // await chain is not): never touch notifiers after disposal.
    if (_disposed) return null;

    try {
      // Coverage-gap recovery: while the cached frontier claims history the
      // merge-state does not contain, re-materialize the delivered local
      // bytes INTO the current state first. Materialization replays every
      // verified segment idempotently (already-applied transactions are
      // no-ops), so a delivery that completed while we were bound heals the
      // state without any position reset; the fork/gap classification of the
      // pipeline below is untouched.
      var gapFilled = false;
      if (_coverageGaps.isNotEmpty) {
        try {
          final localSegments = await _loadLocalVerifiedSegments(_syncRoot!, _store!, _streamId!);
          final healed = SyncStateRebuilder(engine: _engine).materialize(localSegments, into: _state, tracker: _tracker);
          for (final rejection in healed.rejections) {
            _log.fine('coverage-gap healing rejection: $rejection');
          }
          _coverageGaps = _coverageGapsOf(_state, _tracker);
          historyCoverageGap.value = [for (final gap in _coverageGaps) gap.toString()];
          gapFilled = _coverageGaps.isEmpty;
          if (gapFilled) {
            _log.info('journal coverage gap filled from the local mirror; rebuilding derived state');
          }
        } on Object catch (error, stackTrace) {
          _log.warning('coverage-gap healing from the local mirror failed; retrying on the next round', error, stackTrace);
        }
      }

      final result = await _pipeline!.syncOnce(_state, _tracker);
      if (_disposed) return null;
      lastFailures.value = [for (final failure in result.failures) failure.toString()];
      waitingBlobs.value = result.blobs.pending;

      // Delivered bytes may also fill a gap through the ordinary pipeline
      // path; recompute the gap state either way.
      if (_coverageGaps.isNotEmpty) {
        _coverageGaps = _coverageGapsOf(_state, _tracker);
        historyCoverageGap.value = [for (final gap in _coverageGaps) gap.toString()];
        gapFilled = gapFilled || _coverageGaps.isEmpty;
        if (_coverageGaps.isEmpty) {
          _log.info('journal coverage gap filled by delivered bytes; rebuilding derived state');
        }
      }

      if ((result.appliedTransactions > 0 || gapFilled) && _coverageGaps.isEmpty) {
        _preservedState = null;
        // The conflict notifiers follow the state IMMEDIATELY: an observer
        // that can already see the new merge-state fingerprint must never
        // read stale conflict lists while the derived work below is still
        // running.
        _refreshConflictNotifiers();
        final removed = _retiredPageIds();
        final affected = listPages().map((page) => page.pageId).toSet();
        pagesVersion.value++;
        if (gapFilled) {
          await _index.rebuildFromState(_state);
          await _saveTrackerPositions();
        } else {
          await _index.applyTransactions(state: _state, applied: result.applied, positions: _trackerPositionRows());
        }
        _rounds.add(SyncV3Round(affectedPageIds: affected, removedPageIds: removed, remote: true));
      } else {
        // Failures and conflicts still surface even when nothing new merged.
        if (result.failures.isNotEmpty || result.blobs.defects.isNotEmpty) {
          _refreshConflictNotifiers();
        }
        await _saveTrackerPositions();
      }
      return result;
    } on Object catch (error, stackTrace) {
      _log.severe('sync round failed', error, stackTrace);
      // A round in flight during dispose dies here (the index/system it
      // talks to is gone): never touch notifiers after disposal.
      if (!_disposed) {
        lastFailures.value = ['sync round failed: $error'];
      }
      return null;
    }
  }

  List<IndexStreamPosition> _trackerPositionRows() => [
    for (final entry in _tracker.positions.entries)
      IndexStreamPosition(
        streamId: entry.key.canonical,
        lastVerifiedSeq: entry.value.lastVerifiedSeq,
        segmentId: entry.value.segmentId,
        firstSeq: entry.value.firstSeq,
        contentHash: entry.value.contentHash,
        coveredBytes: entry.value.coveredBytes,
        isActive: entry.value.isActive,
        suspended: _tracker.isSuspended(entry.key),
      ),
  ];

  Future<void> _saveTrackerPositions() async {
    if (!_index.isBound) return;
    try {
      await _index.savePositions(_trackerPositionRows());
    } on Object catch (error) {
      _log.warning('failed to persist cached stream positions: $error');
    }
  }

  /// The streams whose contiguously-materialized history (from seq 1) does
  /// not reach the cached verification frontier: [tracker] positions plus
  /// the own durable head when [ownLastSeq] is supplied. A non-empty result
  /// means merge-state is INCOMPLETE below the claimed frontier and must not
  /// be presented as complete.
  List<StreamCoverageGap> _coverageGapsOf(MergeState state, StreamPositionTracker tracker, {int? ownLastSeq, bool warm = false}) {
    if (warm || _stateIsWarm) {
      final expectations = <StreamId, int>{
        for (final entry in tracker.positions.entries)
          if (entry.value.lastVerifiedSeq >= 1) entry.key: entry.value.lastVerifiedSeq,
        if (ownLastSeq != null && ownLastSeq >= 1 && _streamId != null) _streamId!: ownLastSeq,
      };
      final gaps = <StreamCoverageGap>[
        for (final entry in expectations.entries)
          if (state.appliedStreamHead(entry.key.canonical) < entry.value)
            StreamCoverageGap(streamId: entry.key, cachedSeq: entry.value, materializedFloor: state.appliedStreamHead(entry.key.canonical)),
      ]..sort((a, b) => a.streamId.compareTo(b.streamId));
      return gaps;
    }
    final seqsByStream = <StreamId, List<int>>{};
    for (final tx in state.transactions.values) {
      seqsByStream.putIfAbsent(tx.streamId, () => []).add(tx.seq);
    }
    int floor(List<int> seqs) {
      if (seqs.isEmpty) return 0;
      final sorted = [...seqs]..sort();
      var result = 0;
      for (final seq in sorted) {
        if (seq == result + 1) {
          result = seq;
        } else if (seq > result + 1) {
          break;
        }
      }
      return result;
    }

    final expectations = <StreamId, int>{
      for (final entry in tracker.positions.entries)
        if (entry.value.lastVerifiedSeq >= 1) entry.key: entry.value.lastVerifiedSeq,
      if (ownLastSeq != null && ownLastSeq >= 1 && _streamId != null) _streamId!: ownLastSeq,
    };
    final gaps = <StreamCoverageGap>[];
    for (final entry in expectations.entries) {
      final materialized = floor(seqsByStream[entry.key] ?? const []);
      if (materialized < entry.value) {
        gaps.add(StreamCoverageGap(streamId: entry.key, cachedSeq: entry.value, materializedFloor: materialized));
      }
    }
    gaps.sort((a, b) => a.streamId.compareTo(b.streamId));
    return gaps;
  }

  // ------------------------------------------------------------ writer loss

  /// The explicit recovery for lost/unusable writer state (§10): registers a
  /// NEW device identity, starts a NEW stream from seq 1, and rebuilds the
  /// runtime. The old sequence numbers are never reused; saved history in the
  /// journal stays intact and keeps merging through the ordinary sync.
  Future<void>? _recoveryFuture;

  Future<void> recoverLostWriterState() {
    final existing = _recoveryFuture;
    if (existing != null) return existing;

    _BindRequest? request;
    if (!_disposed) {
      final vault = _vault;
      final vaultRoot = _vaultRoot;
      if (vault != null && vaultRoot != null) {
        // Register and invalidate synchronously BEFORE enqueueing recovery so
        // a newer bind/unbind request arriving before or during the queued
        // action always supersedes this request (never the other way round).
        final previousCompleter = _readyCompleter;
        final completer = Completer<void>();
        _invalidatePendingBind();
        request = _BindRequest(vault: vault, completer: completer);
        _latestBindRequest = request;
        _requestedVaultId = vault.id;
        _readyCompleter = completer;
        if (previousCompleter != null && !previousCompleter.isCompleted) previousCompleter.complete();
      }
    }

    late final Future<void> created;
    created = _enqueueLifecycle(() => _recoverLostWriterStateSerialized(request)).whenComplete(() {
      if (identical(_recoveryFuture, created)) _recoveryFuture = null;
    });
    _recoveryFuture = created;
    return created;
  }

  /// Runs inside the single `_lifecycleTail` sequence; calls internal bind
  /// and unbind methods directly so it never deadlocks on its own queue.
  Future<void> _recoverLostWriterStateSerialized(_BindRequest? request) async {
    if (_disposed) {
      throw StateError('the writer is disposed');
    }
    if (request == null) {
      throw StateError('no vault is open');
    }

    final completer = request.completer;
    final vault = request.vault;
    final vaultRoot = vault.rootPath;
    final priorRecoveryRequired = writerStateRecoveryRequired.value;

    try {
      if (request.superseded) return;

      final user = _userService.currentIdentity ?? await _userService.loadIdentity(vaultRoot);
      final oldDevice = _deviceService.currentDevice;
      if (user == null || oldDevice == null) {
        throw StateError('no local user/device identity to recover with');
      }
      if (!_isBindActive(request)) return;

      // 1. Drain in-flight mutations and close any remaining store first so
      // the lost database file can be removed and no mutation uses it.
      await _unbindSerialized();
      if (!_isBindActive(request)) return;

      // 2. New device identity (new stream = new deviceId, never a reused one).
      final newDeviceId = _idService.generateId();
      await _registry.addDevice(deviceId: newDeviceId, name: oldDevice.name);
      if (!_isBindActive(request)) return;
      final newDevice = await _deviceService.resetDeviceIdentity(vaultRoot, newDeviceId, oldDevice.name);
      if (!_isBindActive(request)) return;

      // 3. Explicitly remove the lost database, then create fresh state. This
      // runs ONLY as the explicit user-approved recovery.
      final statePath = WriterStateStore.stateFilePathFor(vaultRoot);
      final file = File(statePath);
      if (await file.exists()) {
        await file.delete();
      }
      if (!_isBindActive(request)) return;

      // 4. Rebind with an explicitly fresh writer state: new device identity,
      // new stream from seq 1, journal rebuild, no welcome recreation. The
      // force-create flag is scoped to this single internal bind call.
      await _bindSerialized(request, forceCreateWriterState: true);
      if (!_isBindActive(request)) return;
      if (status.value != SyncV3Status.ready || _store == null) {
        throw StateError('recovery rebind failed: ${recoveryError.value ?? status.value.name}');
      }
      _log.info('recovered from lost writer state with a new device identity ${newDevice.uuid}');
    } on Object catch (error) {
      if (!_disposed && !request.superseded) {
        if (_vault == null || _vaultRoot == null) {
          // Pre-bind failure wiped the open context in _unbindSerialized:
          // restore vault/root for a retry as long as no newer target won.
          _vault = vault;
          _vaultRoot = vaultRoot;
          _syncRoot = p.join(vaultRoot, '.sync');
          status.value = SyncV3Status.error;
          recoveryError.value = 'Recovery failed: $error';
          writerStateRecoveryRequired.value = priorRecoveryRequired;
        } else if (status.value != SyncV3Status.error) {
          status.value = SyncV3Status.error;
          writerStateRecoveryRequired.value = false;
          recoveryError.value = 'Recovery failed: $error';
        }
      }
      rethrow;
    } finally {
      if (identical(_latestBindRequest, request)) _latestBindRequest = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  Future<void> _refreshDerivedState({bool fullIndexRebuild = true, List<SyncTransaction> incrementalTransactions = const []}) async {
    if (_index.isBound || await _indexReadyOrFalse()) {
      if (fullIndexRebuild) {
        await _index.rebuildFromState(_state);
        await _saveTrackerPositions();
      } else if (incrementalTransactions.isNotEmpty) {
        await _index.applyTransactions(state: _state, applied: incrementalTransactions, positions: _trackerPositionRows());
      } else {
        await _saveTrackerPositions();
      }
    }
    _refreshConflictNotifiers();
    pagesVersion.value++;
  }

  Future<bool> _indexReadyOrFalse() async {
    try {
      await _index.ready;
    } on Object {
      // Reported by the index system's own notifiers.
    }
    return _index.isBound;
  }

  // --------------------------------------------------------------- dispose

  Future<void>? _disposeFuture;

  Future<void> close() => dispose();

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() {
    // Mark disposal synchronously before queueing teardown on the shared
    // lifecycle queue: in-flight bind stages abort before opening state or
    // publishing ready/error, and queued external saves are rejected.
    _disposed = true;
    _requestedVaultId = null;
    _invalidatePendingBind();
    final pending = _readyCompleter;
    _readyCompleter = null;
    if (pending != null && !pending.isCompleted) pending.complete();
    return _enqueueLifecycle(_disposeSerialized);
  }

  Future<void> _disposeSerialized() async {
    // Runs after every earlier bind/unbind on _lifecycleTail and drains
    // _mutationQueue in _unbindSerialized before closing streams/notifiers.
    await _vaultCreatedSub?.cancel();
    _vaultCreatedSub = null;
    await _vaultCreatedSignalSub?.cancel();
    _vaultCreatedSignalSub = null;
    _vaultSystem.removeVaultListener(_onCurrentVaultChanged);
    await _unbindSerialized();
    await _rounds.close();
    status.dispose();
    recoveryError.dispose();
    writerStateRecoveryRequired.dispose();
    recoveryPending.dispose();
    lastFailures.dispose();
    waitingBlobs.dispose();
    historyCoverageGap.dispose();
    fieldConflicts.dispose();
    structuralConflicts.dispose();
    identityConflicts.dispose();
    pagesVersion.dispose();
  }
}

String? owningPageId(MergeState state, String blockId) {
  var current = blockId;
  final guard = <String>{};
  while (guard.add(current)) {
    final block = state.blocks[current];
    if (block == null) return null;
    String? parent = state.displayedParent(current);
    if (parent == null && block.retired && !block.identityConflicted) {
      final placement = block.placement;
      if (placement.headKeys.isNotEmpty) {
        final value = placement.versions[placement.headKeys.first]?.value;
        if (value is Map<String, Object?>) parent = value['parent'] as String?;
      }
    }
    if (parent == null) {
      final type = block.type;
      final value = type.headKeys.length == 1 ? type.versions[type.headKeys.first]?.value : null;
      return value == 'page' ? current : null;
    }
    current = parent;
  }
  return null;
}
