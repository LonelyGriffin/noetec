// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// State rebuild from the shared journal (docs/contracts/sync-transactions-v3.md
// §10, §11.1, STORAGE_REDESIGN_PLAN.md §11–§12): the derived local state —
// merge-state, cached verification positions, and the JSON page
// projections — is fully rebuildable from verified segments. This module
// is the rebuild API: it never touches `.noetec/state.sqlite`
// (irreplaceable writer state: own seq/head, durable outbox, WAL of
// unsaved branches), and it performs no deletions anywhere.

import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/page/schema/page_document.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/page_system/page_v4_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/stream_v3_system/verified_stream_reader.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

/// The result of rebuilding state from a journal.
final class RebuildResult {
  RebuildResult({
    required this.state,
    required this.tracker,
    required this.applied,
    required this.pending,
    required List<String> rejections,
    List<StreamCoverageGap> coverageGaps = const [],
  }) : rejections = List.unmodifiable(rejections),
       coverageGaps = List.unmodifiable(coverageGaps);

  /// The rebuilt merge-state.
  final MergeState state;

  /// The rebuilt cached verification positions: advanced only for streams
  /// whose every new transaction merged successfully.
  final StreamPositionTracker tracker;

  /// Transactions applied during the rebuild.
  final int applied;

  /// Transactions held pending (missing causal parents at the end of the
  /// rebuild — e.g. a tail whose parents were not supplied).
  final List<SyncTransaction> pending;

  /// Per-transaction rejection reasons, for reporting.
  final List<String> rejections;

  /// Streams whose cached verification position claims MORE history than the
  /// delivered bytes materialized: a middle segment (or the whole tail below
  /// the cached frontier) is missing from this delivery, so the rebuilt state
  /// is INCOMPLETE for that stream below the cached sequence. The caller must
  /// NOT present the partial state as complete: preserve previous
  /// projections, surface an explicit recovery-pending state, and catch up
  /// when the missing bytes arrive (delivery gaps are fetchable history, not
  /// forks). Streams without a cached position (fresh bootstrap) never
  /// appear here — the accepted reset risk applies.
  final List<StreamCoverageGap> coverageGaps;
}

/// One stream whose delivered bytes do not cover the cached verification
/// position: everything ABOVE [materializedFloor] up to [cachedSeq] is absent
/// from this delivery.
final class StreamCoverageGap {
  const StreamCoverageGap({required this.streamId, required this.cachedSeq, required this.materializedFloor});

  final StreamId streamId;

  /// The stream's cached verified sequence (locally accepted earlier).
  final int cachedSeq;

  /// The highest sequence contiguously materialized from 1 in this rebuild.
  final int materializedFloor;

  @override
  String toString() => '${streamId.canonical}: cached seq $cachedSeq, materialized only through $materializedFloor (missing ${cachedSeq - materializedFloor} transaction(s))';
}

/// Deterministically rebuilds merge-state and stream positions from
/// verified segments. [segmentsByStream] must already have passed
/// SegmentCodec.readAndVerify; every stream-level decision — growth,
/// spanning finalization, twins, stale, gap, fork — is made by the SAME
/// VerifiedStreamReader the live pipeline and the bind-time materialization
/// use. The transactions are applied in canonical transaction-ID order (a
/// total order independent of delivery order), which converges to the same
/// merge-state as any delivery order for the same verified set (§1).
///
/// A stream's cached position advances only when EVERY new transaction of
/// that stream merged (applied or already applied): any pending,
/// unsupported, or rejected transaction leaves the stream's position at its
/// pre-rebuild value — the successfully applied transactions stay in
/// merge-state idempotently, so a later rebuild that supplies the missing
/// causality retries them and advances then.
class SyncStateRebuilder {
  SyncStateRebuilder({SyncV3MergeEngine? engine, VerifiedStreamReader? streamReader})
    : _engine = engine ?? SyncV3MergeEngine(),
      _reader = streamReader ?? const VerifiedStreamReader();

  final SyncV3MergeEngine _engine;
  final VerifiedStreamReader _reader;

  RebuildResult rebuild(Map<StreamId, List<VerifiedSegment>> segmentsByStream, {MergeState? into, StreamPositionTracker? tracker}) {
    final state = into ?? MergeState();
    final positions = tracker ?? StreamPositionTracker();
    final all = <SyncTransaction>[];
    final freshByStream = <StreamId, List<SyncTransaction>>{};
    final advanceTo = <StreamId, StreamHeadPosition>{};
    for (final entry in segmentsByStream.entries) {
      if (positions.isSuspended(entry.key)) {
        continue; // suspended streams reject everything until a reset (§10)
      }
      final outcome = _reader.evaluate(entry.key, positions.positionOf(entry.key), entry.value);
      switch (outcome) {
        case VerifiedStreamAdvanced(:final head, :final newTransactions):
          all.addAll(newTransactions);
          freshByStream[entry.key] = newTransactions;
          advanceTo[entry.key] = head;
        case VerifiedStreamDuplicate():
        case VerifiedStreamStale():
          // Idempotent re-deliveries: the cached position stays.
          break;
        case VerifiedStreamGap():
          // Keep the cached position; the caller reports the gap. The
          // rebuild never regresses local knowledge.
          break;
        case VerifiedStreamFork():
          positions.suspend(entry.key);
          break;
        case VerifiedStreamInvalid():
          break;
      }
    }
    all.sort((a, b) => a.txId.compareTo(b.txId));

    final appliedResult = _applyTransactions(state, all);

    // Advancement rule: a stream's position only moves when every new
    // transaction it contributed reached applied/alreadyApplied.
    for (final entry in freshByStream.entries) {
      final fullyMerged = entry.value.every((tx) {
        final status = appliedResult.statusOf(tx.txId.canonical);
        return status == ApplyStatus.applied || status == ApplyStatus.alreadyApplied;
      });
      if (fullyMerged) {
        positions.advanceTo(entry.key, advanceTo[entry.key]!);
      }
    }
    return RebuildResult(state: state, tracker: positions, applied: appliedResult.applied, pending: appliedResult.pending, rejections: appliedResult.rejections);
  }

  /// FULL materialization of locally delivered history into an (usually
  /// empty) [into] merge-state — the startup path. Uses the SAME
  /// VerifiedStreamReader as [rebuild] and the live pipeline; the only
  /// difference is what is replayed: the reader's [VerifiedStreamAdvanced]
  /// carries [VerifiedStreamAdvanced.acceptedSegments], the whole legal
  /// chain of the delivery (verified history below the cached frontier,
  /// twins/finalizations of the cached head, and the fresh continuation) —
  /// an empty state needs ALL of those transactions, covered and new.
  ///
  /// The seeded [tracker] stays protection knowledge, not an acceptance
  /// filter: every delivered segment is standalone-verified before it is
  /// used, and materialization NEVER advances or regresses the cached
  /// positions (only a proven fork suspends — suspension is protection and
  /// survives). Gaps and invalid segments are reported and skipped — the
  /// position stays, the missing causality retries when the bytes arrive.
  RebuildResult materialize(Map<StreamId, List<VerifiedSegment>> segmentsByStream, {MergeState? into, StreamPositionTracker? tracker}) {
    final state = into ?? MergeState();
    final positions = tracker ?? StreamPositionTracker();
    final all = <SyncTransaction>[];
    final rejections = <String>[];

    final streams = segmentsByStream.entries.toList()..sort((a, b) => a.key.compareTo(b.key));
    final collectedSeqs = <StreamId, List<int>>{};
    for (final entry in streams) {
      final stream = entry.key;
      if (positions.isSuspended(stream)) {
        rejections.add('${stream.canonical}: suspended before materialization; its transactions stay quarantined');
        continue;
      }
      final cached = positions.positionOf(stream);
      final seqs = collectedSeqs.putIfAbsent(stream, () => []);
      final outcome = _reader.evaluate(stream, cached, entry.value);
      void replay(List<VerifiedSegment> segments) {
        for (final segment in segments) {
          all.addAll(segment.transactions);
          seqs.addAll([for (final tx in segment.transactions) tx.seq]);
        }
      }

      switch (outcome) {
        case VerifiedStreamAdvanced(:final acceptedSegments):
          replay(acceptedSegments);
        case VerifiedStreamDuplicate(:final acceptedSegments):
        case VerifiedStreamStale(:final acceptedSegments):
          // Already covered by the cached position: the bytes passed
          // standalone verification in THIS process, so replaying them is
          // safe; the empty state still needs their transactions.
          replay(acceptedSegments);
        case VerifiedStreamGap(:final expectedSeq, :final foundSeq, :final detail, :final acceptedSegments):
          replay(acceptedSegments);
          rejections.add(
            '${stream.canonical}: gap: expected $expectedSeq, found $foundSeq${detail == null ? '' : ' ($detail)'}; the covered prefix stays, the tail retries on delivery',
          );
        case VerifiedStreamFork(:final detail, :final acceptedSegments):
          replay(acceptedSegments);
          positions.suspend(stream);
          rejections.add('${stream.canonical}: fork: $detail (stream suspended; its contradicting transactions were not materialized)');
        case VerifiedStreamInvalid(:final detail):
          rejections.add('${stream.canonical}: invalid delivery: $detail');
      }
    }
    all.sort((a, b) => a.txId.compareTo(b.txId));

    final appliedResult = _applyTransactions(state, all);
    rejections.addAll(appliedResult.rejections);

    // Coverage-gap detection: for every stream with a cached position, the
    // materialized transactions MUST cover the cached range contiguously
    // from 1. A gap below the cached frontier (a missing middle segment or
    // a partial delivery) would otherwise silently materialize INCOMPLETE
    // history while the cached position makes the tail look covered — the
    // caller must preserve previous projections and surface recovery
    // pending instead of showing the partial state as complete.
    final coverageGaps = <StreamCoverageGap>[];
    for (final entry in streams) {
      final cached = positions.positionOf(entry.key);
      if (cached == null) continue;
      final seqs = collectedSeqs[entry.key] ?? const <int>[];
      final floor = _contiguousFloor(seqs);
      if (floor < cached.lastVerifiedSeq) {
        coverageGaps.add(StreamCoverageGap(streamId: entry.key, cachedSeq: cached.lastVerifiedSeq, materializedFloor: floor));
      }
    }

    return RebuildResult(state: state, tracker: positions, applied: appliedResult.applied, pending: appliedResult.pending, rejections: rejections, coverageGaps: coverageGaps);
  }

  /// The highest N such that every sequence 1..N is present in [seqs].
  static int _contiguousFloor(List<int> seqs) {
    if (seqs.isEmpty) return 0;
    final sorted = [...seqs]..sort();
    var floor = 0;
    for (final seq in sorted) {
      if (seq == floor + 1) {
        floor = seq;
      } else if (seq > floor + 1) {
        break;
      }
    }
    return floor;
  }

  /// The shared application pass: canonical transaction order with a
  /// pending-on-missing-parents retry loop (total order is application
  /// order, never a classification input). Duplicate deliveries (a sealed
  /// and an active copy of one segment) merge idempotently.
  _ApplyPassResult _applyTransactions(MergeState state, List<SyncTransaction> all) {
    final rejections = <String>[];
    final pending = <SyncTransaction>[];
    final finalStatus = <String, ApplyStatus>{};
    var applied = 0;
    var remaining = all;
    while (remaining.isNotEmpty) {
      final deferred = <SyncTransaction>[];
      var progressed = false;
      for (final tx in remaining) {
        final result = _engine.apply(state, tx);
        switch (result.status) {
          case ApplyStatus.applied:
            applied++;
            progressed = true;
          case ApplyStatus.alreadyApplied:
            progressed = true;
          case ApplyStatus.pending:
            deferred.add(tx);
          case ApplyStatus.unsupported:
          case ApplyStatus.rejected:
            rejections.add('${tx.txId.canonical}: ${result.status.name}${result.reason == null ? '' : ' (${result.reason})'}');
            progressed = true; // a rejected transaction is decided, not deferred
        }
        finalStatus[tx.txId.canonical] = result.status;
      }
      remaining = deferred;
      if (!progressed) break; // only pending-on-missing-parents left
    }
    pending.addAll(remaining);
    return _ApplyPassResult(applied: applied, pending: pending, rejections: rejections, finalStatus: finalStatus);
  }
}

final class _ApplyPassResult {
  _ApplyPassResult({required this.applied, required this.pending, required this.rejections, required this.finalStatus});

  final int applied;
  final List<SyncTransaction> pending;
  final List<String> rejections;
  final Map<String, ApplyStatus> finalStatus;

  ApplyStatus? statusOf(String txCanonical) => finalStatus[txCanonical];
}

/// One page's worth of rebuilt projection data, in document preorder
/// (STORAGE_REDESIGN_PLAN.md §6). The page ROOT block lives only in the
/// envelope ([pageId] + [rootProps]); [blocks] holds the descendants in
/// sibling order (the projection format does not store order keys).
final class RebuiltPage {
  RebuiltPage({required this.pageId, required this.rootProps, required List<PageBlock> blocks}) : blocks = List.unmodifiable(blocks);

  final String pageId;

  /// The resolved properties of the page root block (e.g. `title`).
  final Map<String, Object?> rootProps;

  /// Descendant blocks in document preorder; never contains the root.
  final List<PageBlock> blocks;
}

/// Rebuilds JSON page projections from merge-state via the real page v4
/// codec. The projections are derived and replaceable: the merge-state
/// (the verified journal) is the authority, so a rebuild NEVER writes
/// page files and never rejects unresolved state — conflicted or isolated
/// blocks are simply not part of the displayed projection until their
/// explicit resolution transaction lands in merge-state.
class ProjectionRebuilder {
  ProjectionRebuilder({SyncV3MergeEngine? engine}) : _engine = engine ?? SyncV3MergeEngine();

  final SyncV3MergeEngine _engine;

  /// The current page roots (live `type == 'page'` blocks at the virtual
  /// vault root), sorted by block ID for determinism.
  List<String> pageRoots(MergeState state) {
    final roots = _engine.orderedChildren(state, null).where((id) => _typeOf(state, id) == 'page').toList()..sort();
    return roots;
  }

  /// The rebuilt projection of one page: the root's properties for the
  /// envelope plus every live descendant in document preorder. Returns
  /// `null` when [pageId] is not a known block.
  RebuiltPage? rebuildPage(MergeState state, String pageId) {
    if (!state.blocks.containsKey(pageId)) return null;
    final blocks = <PageBlock>[];
    void visit(String blockId) {
      final block = state.blocks[blockId];
      if (block == null || block.identityConflicted || block.retired) return;
      final displayed = state.displayedPlacement(blockId);
      if (displayed == null) return;
      final type = _singleValue(state, blockId, 'type');
      final props = _resolvedProps(state, blockId);
      final parent = state.displayedParent(blockId);
      blocks.add(
        PageBlock(
          id: blockId,
          type: type is String ? type : '',
          // Page v4 (§4): a direct child of the page root carries a null
          // parent; only deeper descendants reference another block of the
          // same page.
          parentId: parent == pageId ? null : parent,
          props: props.isEmpty ? null : props,
          segments: _segmentsOf(_singleValue(state, blockId, 'content')),
        ),
      );
      for (final child in _engine.orderedChildren(state, blockId)) {
        visit(child);
      }
    }

    for (final child in _engine.orderedChildren(state, pageId)) {
      visit(child);
    }
    final rootProps = _resolvedProps(state, pageId);
    return RebuiltPage(pageId: pageId, rootProps: rootProps, blocks: blocks);
  }

  /// The canonical page v4 bytes of one rebuilt projection: the root block
  /// appears ONLY as the envelope `id`/`props`, never inside `blocks`;
  /// descendants carry `parent` (absent parent = direct child of the root)
  /// and typed inline `segments`. The result round-trips through
  /// PageV4Codec.decode → encode byte-for-byte (§14 read/write identity).
  List<int> projectionBytes(RebuiltPage page) {
    final document = PageDocument(pageId: page.pageId, props: page.rootProps.isEmpty ? null : page.rootProps, blocks: page.blocks);
    return PageV4Codec.encode(document);
  }

  String? _typeOf(MergeState state, String blockId) => _singleValue(state, blockId, 'type') as String?;

  Object? _singleValue(MergeState state, String blockId, String field) {
    final block = state.blocks[blockId];
    if (block == null) return null;
    final family = switch (field) {
      'type' => block.type,
      'content' => block.content,
      _ => block.props[field.substring('props.'.length)],
    };
    if (family == null || family.headKeys.length != 1) return null;
    return family.versions[family.headKeys.first]?.value;
  }

  Map<String, Object?> _resolvedProps(MergeState state, String blockId) {
    final block = state.blocks[blockId];
    if (block == null) return const {};
    final result = <String, Object?>{};
    for (final entry in block.props.entries) {
      final family = entry.value;
      if (family.headKeys.length != 1) continue;
      final value = family.versions[family.headKeys.first]?.value;
      if (value == null || identical(value, propDeleted)) continue;
      result[entry.key] = value;
    }
    return result;
  }

  /// Converts a stored rich-text content value into typed inline values;
  /// `null`/absent stays absent.
  List<InlineValue>? _segmentsOf(Object? content) {
    if (content is! List<Object?>) return null;
    return [
      for (final inline in content)
        if (inline is Map<String, Object?>)
          InlineValue(inline['type'] as String, {
            for (final entry in inline.entries)
              if (entry.key != 'type') entry.key: entry.value,
          }),
    ];
  }
}
