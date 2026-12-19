// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The sync v3 pipeline: one ordinary synchronization round
// (docs/contracts/sync-transactions-v3.md §10–§11, sync-security-v3 §9,
// STORAGE_REDESIGN_PLAN.md этап 4). The round exchanges stream heads with
// one peer through a [SyncTransport], transfers the missing segment files,
// verifies every byte before it influences anything (segments: §9.2), and
// classifies the verified set through the SINGLE VerifiedStreamReader — the
// same algorithm the bind-time materialization and the state rebuilder use.
// New transactions are applied to merge-state atomically and the cached
// verification position advances only together with a fully successful
// merge; HLC drift is reported as warnings only.
//
// Failures are collected with source and reason; NOTHING in a round
// rewrites, truncates, or deletes source files, regresses verified state,
// merges two materialized states, or touches writer state (own seq/head,
// durable outbox, WAL of unsaved branches). An invalid active segment
// leaves prior verified state exactly as it was.

import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/stream_v3_system/hlc_drift.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/stream_v3_system/verified_stream_reader.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/blob_sync.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_authorization.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';

/// One failure of a sync round, reported with its source and reason
/// (sync-security-v3 §9). Failures never change merge-state or verified
/// positions.
final class SyncFailure {
  SyncFailure({required this.source, required this.reason});

  /// What failed: a sync-relative path or a stream ID.
  final String source;
  final String reason;

  @override
  String toString() => 'sync failure ($source): $reason';
}

/// How one stream's round ended.
enum StreamSyncStatus {
  /// New verified transactions were applied.
  advanced,

  /// Nothing new; the peer's head is at or below the cached position.
  upToDate,

  /// The stream is suspended after a fork; explicit recovery (reset)
  /// required.
  suspended,

  /// A sequence range needs intermediate segments first.
  gap,

  /// The stream's user or device is not active in the accepted registries;
  /// contributions suspended (local data preserved).
  unauthorized,

  /// Every fetched file failed verification.
  rejected,
}

/// Per-stream round summary.
final class StreamSyncSummary {
  StreamSyncSummary({required this.streamId, required this.status, this.appliedTransactions = 0, this.lastVerifiedSeq = 0});

  final StreamId streamId;
  final StreamSyncStatus status;
  final int appliedTransactions;

  /// The cached verified sequence after the round.
  final int lastVerifiedSeq;
}

/// The result of one sync round.
final class SyncRoundResult {
  SyncRoundResult({
    required List<SyncFailure> failures,
    required List<HlcDriftWarning> driftWarnings,
    required List<StreamSyncSummary> streams,
    required this.appliedTransactions,
    List<SyncTransaction> applied = const [],
    this.blobs = BlobSyncOutcome.none,
  }) : failures = List.unmodifiable(failures),
       driftWarnings = List.unmodifiable(driftWarnings),
       streams = List.unmodifiable(streams),
       applied = List.unmodifiable(applied);

  final List<SyncFailure> failures;
  final List<HlcDriftWarning> driftWarnings;
  final List<StreamSyncSummary> streams;
  final int appliedTransactions;

  /// The transactions this round newly applied, in apply order — exactly
  /// what an incremental index apply needs to update the affected rows
  /// without a full rebuild.
  final List<SyncTransaction> applied;

  /// Blob delivery for the references carried by this round's applied
  /// transactions. A referenced object that has not arrived is a pending
  /// waiting state here, never a round failure (content-addressed-blobs-v1
  /// §5). [BlobSyncOutcome.none] when no blob store is wired.
  final BlobSyncOutcome blobs;
}

/// Runs ordinary sync rounds against one peer transport.
class SyncPipeline {
  SyncPipeline({
    required this.crypto,
    required this.transport,
    required this.ownStreamId,
    VerifiedRegistries? registries,
    SyncRegistriesProvider? registriesProvider,
    SegmentCodec? segmentCodec,
    SyncV3MergeEngine? mergeEngine,
    HlcDriftMonitor? driftMonitor,
    VerifiedStreamReader? streamReader,
    BlobStore? blobStore,
    CausalHistoryResolver? historyResolver,
  }) : _historyResolver = historyResolver,
       _staticRegistries = registries,
       _registriesProvider = registriesProvider,
       _segmentCodec = segmentCodec ?? const SegmentCodec(),
       _mergeEngine = mergeEngine ?? SyncV3MergeEngine(),
       _driftMonitor = driftMonitor ?? HlcDriftMonitor(ownStreamId: ownStreamId),
       _reader = streamReader ?? const VerifiedStreamReader(),
       _blobStore = blobStore {
    if (registries == null && registriesProvider == null) {
      throw ArgumentError('either registries or registriesProvider is required');
    }
  }

  final ICryptoService crypto;

  /// The peer side of this round's synchronization.
  final SyncTransport transport;

  /// The local device's stream: never synced from the peer, never
  /// drift-warned against itself.
  final StreamId ownStreamId;

  final CausalHistoryResolver? _historyResolver;
  final VerifiedRegistries? _staticRegistries;
  final SyncRegistriesProvider? _registriesProvider;

  /// Transaction IDs already drift-warned in earlier rounds: a warning is
  /// reported once per transaction, never repeated between rounds (§9.1 —
  /// drift reporting changes nothing about merge, and re-warning the same
  /// record is noise).
  final Set<String> _driftReported = {};

  final SegmentCodec _segmentCodec;
  final SyncV3MergeEngine _mergeEngine;
  final HlcDriftMonitor _driftMonitor;

  /// The single stream reader: growth, spanning finalization, twins, stale,
  /// gap, and fork all classify here — the pipeline has no rules of its own.
  final VerifiedStreamReader _reader;

  /// Local blob store for this vault. When wired, every blob reference
  /// carried by a newly applied transaction is resolved after the stream
  /// pass: already-published objects are a no-op, missing objects are
  /// fetched through the transport and verified before publication, and
  /// still-missing objects are reported as pending (a waiting state, §5)
  /// and re-requested on later rounds.
  final BlobStore? _blobStore;

  /// References whose objects have not arrived yet, remembered across
  /// rounds so the next round re-requests them (§5: a reader MAY request
  /// the object again from the shared folder, server, or peers).
  final Map<String, BlobReference> _pendingBlobs = {};

  /// The registries authorizing this round. A provider (refreshed every
  /// round) wins over the static value; `null` is fail-closed: the round
  /// applies no new contributions while local data stays preserved.
  Future<VerifiedRegistries?> _registriesForRound() => _registriesProvider?.currentRegistries() ?? Future.value(_staticRegistries);

  /// Runs one round: merges everything the peer has and the local state
  /// has not verified yet into [state]/[tracker], and reports. Safe to call
  /// repeatedly (idempotent deliveries are no-ops) and safe to call with a
  /// fully empty local state (bootstrap).
  Future<SyncRoundResult> syncOnce(MergeState state, StreamPositionTracker tracker) async {
    final failures = <SyncFailure>[];
    final summaries = <StreamSyncSummary>[];
    final appliedTransactions = <SyncTransaction>[];
    var appliedTotal = 0;

    final registries = await _registriesForRound();
    if (registries == null) {
      failures.add(SyncFailure(source: 'registries', reason: 'registries unavailable or unverifiable: round fails closed, no contributions applied (§9)'));
      return SyncRoundResult(failures: failures, driftWarnings: const [], streams: const [], appliedTransactions: 0);
    }

    // ------------------------------------------------------------ streams
    final discovery = await transport.discoverStreams();
    for (final rejection in discovery.rejections) {
      failures.add(SyncFailure(source: rejection.source, reason: rejection.reason));
    }
    final discovered = [...discovery.streams]..sort((a, b) => a.streamId.compareTo(b.streamId));
    for (final stream in discovered) {
      if (stream.streamId == ownStreamId) continue;
      final summary = await _syncStream(registries, stream, state, tracker, failures, appliedTransactions);
      summaries.add(summary);
      appliedTotal += summary.appliedTransactions;
    }

    // ------------------------------------------------------ blob delivery
    // References carried by this round's applied transactions resolve AFTER
    // the stream pass: a reference that arrives before its object is a
    // waiting state (pending), never a signature failure or a rejected
    // transaction (content-addressed-blobs-v1 §5). Objects verify before
    // they become visible locally. Still-pending references are remembered
    // and re-requested on every later round until their object verifies.
    var blobs = BlobSyncOutcome.none;
    final blobStore = _blobStore;
    if (blobStore != null) {
      final references = <String, BlobReference>{};
      final defects = <String>[];
      for (final tx in appliedTransactions) {
        for (final entry in scanBlobReferences(tx)) {
          if (entry.reference != null) {
            references.putIfAbsent(entry.reference!.identityKey, () => entry.reference!);
          } else {
            defects.add('${tx.txId.canonical}: ${entry.defect}');
          }
        }
      }
      for (final reference in _pendingBlobs.values) {
        references.putIfAbsent(reference.identityKey, () => reference);
      }
      if (references.isNotEmpty || defects.isNotEmpty) {
        final outcome = await BlobSyncFetcher(localStore: blobStore).fetchMissing(transport, references.values.toList());
        // Pending objects are retried on later rounds; so are rejected
        // deliveries — a corrupt object today is retried after the owner
        // republishes (§5: a reader MAY request the object again).
        _pendingBlobs
          ..clear()
          ..addEntries([
            for (final reference in outcome.pending) MapEntry(reference.identityKey, reference),
            for (final failure in outcome.rejected) MapEntry(failure.reference.identityKey, failure.reference),
          ]);
        blobs = BlobSyncOutcome(
          fetched: outcome.fetched,
          alreadyAvailable: outcome.alreadyAvailable,
          pending: outcome.pending,
          rejected: outcome.rejected,
          defects: List.unmodifiable(defects),
        );
      }
    }

    // Report drift for everything merged that is not ours — each
    // transaction at most once across rounds, without touching merge.
    // Summaries carry the same stream/HLC metadata as the full transactions.
    final driftWarnings = <HlcDriftWarning>[];
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final tx in state.transactions.values) {
      if (tx.streamId == ownStreamId) continue;
      if (!_driftReported.add(tx.txId.canonical)) continue;
      final warning = _driftMonitor.evaluateKey(streamId: tx.streamId, transactionId: tx.txId, hlcKey: tx.hlcKey, localTimeMs: now);
      if (warning != null) {
        driftWarnings.add(warning);
      } else {
        _driftReported.remove(tx.txId.canonical);
      }
    }

    return SyncRoundResult(failures: failures, driftWarnings: driftWarnings, streams: summaries, appliedTransactions: appliedTotal, applied: appliedTransactions, blobs: blobs);
  }

  Future<StreamSyncSummary> _syncStream(
    VerifiedRegistries registries,
    StreamDiscovery discovery,
    MergeState state,
    StreamPositionTracker tracker,
    List<SyncFailure> failures,
    List<SyncTransaction> appliedOut,
  ) async {
    final stream = discovery.streamId;

    // Authorization BEFORE any merge (§9 step 4): an inactive user or
    // device suspends new contributions while local data stays preserved.
    final key = registries.keyForActiveStream(stream);
    if (key == null) {
      failures.add(SyncFailure(source: stream.canonical, reason: 'stream is not authorized: user or device is missing or inactive in the accepted registries (§7)'));
      return StreamSyncSummary(streamId: stream, status: StreamSyncStatus.unauthorized);
    }
    final cached = tracker.positionOf(stream);
    if (tracker.isSuspended(stream)) {
      return StreamSyncSummary(streamId: stream, status: StreamSyncStatus.suspended, lastVerifiedSeq: cached?.lastVerifiedSeq ?? 0);
    }

    // Active conflict: more than one file claims to be the current active
    // segment. No winner is picked (§8): the active side stays unapplied
    // (sealed history below it may still advance) and the conflict is
    // reported for the owner to resolve.
    final activeFiles = discovery.hasActiveConflict ? const <DiscoveredSegmentFile>[] : discovery.actives;

    // Fetch and standalone-verify the applicable segment files (discovery
    // is the source of truth; the state.json hint is never proof). All
    // stream-level decisions — growth, spanning finalization, twins, stale,
    // gap, fork — belong to the single reader below.
    //
    // The SAME cached-frontier filter the warm bind uses: sealed history
    // below the cached head is never read in an ordinary round — only the
    // cached head's segment (any role) and segments after it can change the
    // outcome. When the peer lists NOTHING at/above the frontier, fall back
    // to the full listing so the single reader classifies the delivery
    // honestly (stale/gap) instead of a silent skip.
    final applicable = [...discovery.sealed, ...activeFiles];
    final filtered = filterSegmentsAtOrAboveFrontier(applicable, cached);
    final toFetch = filtered.isEmpty ? applicable : filtered;
    final verified = <VerifiedSegment>[];
    for (final file in toFetch) {
      final bytes = await transport.fetchSegmentBytes(stream, file.fileName);
      if (bytes == null) {
        failures.add(SyncFailure(source: '${stream.canonical}/${file.fileName}', reason: 'listed by discovery but unreadable'));
        continue;
      }
      final result = await _segmentCodec.readAndVerify(
        bytes,
        SegmentReadRequest(streamId: stream, segmentId: file.segmentId, publicKeyBase64Url: key, sealedFile: !file.isActive),
        crypto,
      );
      switch (result) {
        case SegmentReadValid(:final segment):
          verified.add(segment);
        case SegmentReadInvalid(:final rejection):
          failures.add(SyncFailure(source: '${stream.canonical}/${file.fileName}', reason: rejection.toString()));
      }
    }
    if (verified.isEmpty) {
      final status = discovery.hasActiveConflict ? StreamSyncStatus.gap : StreamSyncStatus.rejected;
      return StreamSyncSummary(streamId: stream, status: status, lastVerifiedSeq: cached?.lastVerifiedSeq ?? 0);
    }

    // THE classification: one algorithm for the whole delivery — sealed
    // spanning finalization, active growth, rotation twins, continuations,
    // stale copies, gaps, and forks are all the same rules here as at bind
    // and in the state rebuilder.
    final outcome = _reader.evaluate(stream, cached, verified);
    switch (outcome) {
      case VerifiedStreamAdvanced(:final head, :final newTransactions):
        final failuresBefore = failures.length;
        final applied = await _applyAll(state, newTransactions, failures, stream, appliedOut);
        if (failures.length != failuresBefore) {
          // Merge did not accept every new transaction (pending/unsupported/
          // rejected): the cached position stays where it was so the next
          // round retries delivery and only a fully merged suffix ever
          // advances the head.
          failures.add(SyncFailure(source: stream.canonical, reason: 'merge incomplete: cached head preserved at seq ${cached?.lastVerifiedSeq ?? 0} for a retry (§10)'));
          return StreamSyncSummary(streamId: stream, status: StreamSyncStatus.upToDate, appliedTransactions: applied.length, lastVerifiedSeq: cached?.lastVerifiedSeq ?? 0);
        }
        tracker.advanceTo(stream, head);
        return StreamSyncSummary(
          streamId: stream,
          status: applied.isEmpty && outcome.wasFinalizationOnly ? StreamSyncStatus.upToDate : StreamSyncStatus.advanced,
          appliedTransactions: applied.length,
          lastVerifiedSeq: head.lastVerifiedSeq,
        );
      case VerifiedStreamDuplicate(:final kept):
      case VerifiedStreamStale(:final kept):
        return StreamSyncSummary(streamId: stream, status: StreamSyncStatus.upToDate, lastVerifiedSeq: kept.lastVerifiedSeq);
      case VerifiedStreamGap(:final kept, :final expectedSeq, :final foundSeq, :final detail):
        failures.add(
          SyncFailure(
            source: stream.canonical,
            reason: 'gap: expected sequence $expectedSeq, peer supplied $foundSeq${detail == null ? '' : ' ($detail)'}; fetch the missing intermediate segments first (§10)',
          ),
        );
        return StreamSyncSummary(streamId: stream, status: StreamSyncStatus.gap, lastVerifiedSeq: kept?.lastVerifiedSeq ?? 0);
      case VerifiedStreamFork(:final kept, :final detail):
        tracker.suspend(stream);
        failures.add(SyncFailure(source: stream.canonical, reason: 'fork: $detail'));
        return StreamSyncSummary(streamId: stream, status: StreamSyncStatus.suspended, lastVerifiedSeq: kept.lastVerifiedSeq);
      case VerifiedStreamInvalid(:final detail):
        failures.add(SyncFailure(source: stream.canonical, reason: 'invalid delivery: $detail'));
        return StreamSyncSummary(streamId: stream, status: StreamSyncStatus.rejected, lastVerifiedSeq: cached?.lastVerifiedSeq ?? 0);
    }
  }

  /// Applies [transactions] to merge-state, collecting the freshly applied
  /// ones into [appliedOut] (idempotent re-deliveries are not collected).
  /// Returns the applied transactions.
  Future<List<SyncTransaction>> _applyAll(
    MergeState state,
    List<SyncTransaction> transactions,
    List<SyncFailure> failures,
    StreamId stream,
    List<SyncTransaction> appliedOut,
  ) async {
    final applied = <SyncTransaction>[];
    for (final tx in transactions) {
      var result = _mergeEngine.apply(state, tx);
      final resolver = _historyResolver;
      var historyFailed = false;
      for (
        var attempt = 0;
        attempt < 32 && result.status == ApplyStatus.pending && resolver != null && (result.missingTransactions.isNotEmpty || result.missingVersions.isNotEmpty);
        attempt++
      ) {
        try {
          await resolver(state, result);
        } on Object catch (error) {
          failures.add(SyncFailure(source: tx.txId.canonical, reason: 'causal history unavailable: $error'));
          historyFailed = true;
          break;
        }
        result = _mergeEngine.apply(state, tx);
      }
      if (historyFailed) {
        continue;
      }
      switch (result.status) {
        case ApplyStatus.applied:
          applied.add(tx);
        case ApplyStatus.alreadyApplied:
          break; // idempotent re-delivery (§10)
        case ApplyStatus.pending:
          failures.add(SyncFailure(source: tx.txId.canonical, reason: 'held pending: ${result.reason ?? 'missing causal dependency'} (§3)'));
        case ApplyStatus.unsupported:
          failures.add(SyncFailure(source: tx.txId.canonical, reason: 'unsupported: ${result.reason ?? 'unknown required semantics'} (§3)'));
        case ApplyStatus.rejected:
          failures.add(SyncFailure(source: tx.txId.canonical, reason: 'rejected: ${result.reason ?? 'protocol violation'}'));
      }
    }
    appliedOut.addAll(applied);
    return applied;
  }
}
