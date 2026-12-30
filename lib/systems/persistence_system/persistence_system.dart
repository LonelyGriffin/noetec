// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The save pipeline facade over the sync v3 runtime
// (openspec/reference/sync-transactions-v3.md §12, decisions-rationale.md §Journal-only storage and modular monolith):
//
// editor action → durable unsaved-branch WAL (BranchWalRecord in
// `.noetec/state.sqlite`) → VaultRuntimeAdapter.publishSave (outbox → CAS blobs →
// signed journal → merge/index → complete) → branch re-base and clean state.
//
// The branch stays attached to its ORIGINAL BlockSaveBase: remote updates
// never rebase it, and a save builds its transaction from the original base
// versions through SaveTransactionBuilder (changed fields only, created IDs,
// deletions derived from base/current, placements/order keys). saveAll builds ONE vault-wide
// transaction. A save is reported clean only after the full §12 chain
// completes; anything earlier is recovery pending.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:noetec/entity/json_values.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/page_edit_action.dart';
import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_record.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/vault/closing_event.dart';
import 'package:noetec/systems/vault/vault_system.dart';

enum PageSaveState { clean, dirty, saving, error }

final class _PageSaveSession {
  const _PageSaveSession({required this.page, required this.branch, required this.notifier, required this.generation, required this.revision});

  final PageEntity? page;
  final UnsavedEditorBranch branch;
  final ValueNotifier<PageSaveInfo>? notifier;
  final int generation;
  final int revision;
}

final class PageSaveInfo {
  final PageSaveState state;
  final DateTime? lastSaved;
  final String? lastError;

  /// True when [lastError] comes from blocked branch-WAL recovery (a
  /// corrupted durable branch record), as opposed to an ordinary save
  /// failure. The editor surfaces an explicit "keep the current page and
  /// stop protecting" action only for these: the durable record still holds
  /// the edits a save would leave unrecovered.
  final bool recoveryBlocked;

  const PageSaveInfo({this.state = PageSaveState.clean, this.lastSaved, this.lastError, this.recoveryBlocked = false});

  PageSaveInfo copyWith({PageSaveState? state, DateTime? lastSaved, String? lastError, bool? recoveryBlocked}) => PageSaveInfo(
    state: state ?? this.state,
    lastSaved: lastSaved ?? this.lastSaved,
    lastError: lastError ?? this.lastError,
    recoveryBlocked: recoveryBlocked ?? this.recoveryBlocked,
  );
}

class PersistenceSystem {
  PersistenceSystem({required PageSystem pageSystem, required VaultRuntimeAdapter sync, required VaultSystem vaultSystem})
    : _pageSystem = pageSystem,
      _sync = sync,
      _vaultSystem = vaultSystem {
    _vaultSystem.currentVault.addListener(_onVaultChanged);
    _pageClosedSub = _pageSystem.pageClosed.listen(_onPageClosed);
    _pageCreatedSub = _pageSystem.pageCreated.listen(_onPageCreated);
    _pageSystem.pageRecoveryHandler = _recoverBranch;
    _changesSub = _sync.changes.listen(_onChanges);
    _closingSub = _vaultSystem.closing.listen(_onClosing);
  }

  static final Logger _log = Logger('PersistenceSystem');

  final PageSystem _pageSystem;
  final VaultRuntimeAdapter _sync;
  final VaultSystem _vaultSystem;
  final MergeEngine _engine = MergeEngine();
  final Map<String, ValueNotifier<PageSaveInfo>> _saveStates = {};
  final Map<String, UnsavedEditorBranch> _branches = {};
  final Map<String, int> _branchGenerations = {};
  final Map<String, int> _branchRevisions = {};
  final Map<String, Timer> _branchTimers = {};
  final Set<String> _branchRecoveryBlocked = {};
  StreamSubscription<String>? _pageClosedSub;
  StreamSubscription<String>? _pageCreatedSub;
  StreamSubscription<VaultChangesEvent>? _changesSub;
  StreamSubscription<ClosingEvent>? _closingSub;

  /// Saves are serialized: seq numbers, outbox records, and branch re-bases
  /// must never interleave.
  Future<void> _saveChain = Future.value();

  /// Debounce between the last edit and the durable branch WAL write.
  static const _branchPersistDelay = Duration(milliseconds: 300);

  ValueNotifier<PageSaveInfo> saveStateOf(String pageId) => _saveStates.putIfAbsent(pageId, () => ValueNotifier(const PageSaveInfo()));

  // ------------------------------------------------------------ branch WAL

  /// The save base of every SAVED block of [pageId] — walked from
  /// merge-state, NOT from the open editor model: a block the editor already
  /// deleted still has saved state, and its absence from the model is exactly
  /// what makes it a deletion at save time. Throws [StateError] when a field
  /// or placement is conflicted: editing must start from resolved state
  /// (§5.1) and the caller surfaces the conflict instead of silently picking
  /// a side.
  UnsavedEditorBranch _captureBranch(String pageId) {
    final base = <BlockSaveBase>[];
    final blockIds = _savedBlockIdsOf(pageId);
    final errors = <String>[];
    for (final blockId in blockIds) {
      try {
        base.add(_sync.captureBase(blockId));
      } on ArgumentError {
        // A block the editor created but never saved has no saved state:
        // it is a creation at save time (its ID rides in the branch's
        // created set), so it contributes no base entry.
        continue;
      } on StateError catch (error) {
        errors.add(error.message);
      }
    }
    if (errors.isNotEmpty) {
      throw StateError('page $pageId has unresolved conflicts; resolve them before editing or saving: ${errors.join('; ')}');
    }
    return UnsavedEditorBranch(base: base);
  }

  /// The saved block ids of a page, walked from merge-state (the authority
  /// for saved content), including blocks the open model no longer shows.
  List<String> _savedBlockIdsOf(String pageId) {
    final state = _sync.mergeState;
    final result = <String>[];
    void walk(String blockId) {
      result.add(blockId);
      for (final child in _engine.orderedChildren(state, blockId)) {
        walk(child);
      }
    }

    if (!state.blocks.containsKey(pageId)) return result;
    // The page root itself lives in the envelope, never in the editor model,
    // so it is not part of the editor save base — only its descendants are.
    for (final child in _engine.orderedChildren(state, pageId)) {
      walk(child);
    }
    return result;
  }

  void _onAction(String pageId, PageEditAction action) {
    if (_sync.writerState == null) return;
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;
    if (_branchRecoveryBlocked.contains(pageId)) return;

    var branch = _branches[pageId];
    if (branch == null) {
      try {
        branch = _captureBranch(pageId);
      } on StateError catch (error) {
        final notifier = saveStateOf(pageId);
        notifier.value = notifier.value.copyWith(state: PageSaveState.error, lastError: error.message);
        return;
      }
      _branches[pageId] = branch;
      _branchGenerations[pageId] = (_branchGenerations[pageId] ?? 0) + 1;
    }

    switch (action) {
      case BlockSplitAction(:final newBlockId):
        branch.createdBlockIds.add(newBlockId);
      default:
        break;
    }

    // State-based WAL: records the FULL current editor state and created IDs
    // so restart replay never generates random IDs. Deletions are derived from
    // the base-current diff at save/recovery time rather than staged per action.
    // A root-level editor block's save parent is the page root block in
    // merge-state (matching BlockSaveBase.captureFrom).
    try {
      final snapshot = _snapshotPage(page, branch);
      branch.current
        ..clear()
        ..addAll(snapshot);
    } on StateError catch (error) {
      _log.warning('cannot snapshot page $pageId into the branch WAL: $error');
      return;
    }
    _branchRevisions[pageId] = (_branchRevisions[pageId] ?? 0) + 1;
    markDirty(pageId);
    _scheduleBranchPersist(pageId);
  }

  /// The full rich-text content value of a block: every segment carries its
  /// wire inline type and all unknown fields, so ref/blob/unknown inlines
  /// and non-text types survive an unrelated text edit byte-for-byte. A block
  /// with `content: null` ([TextBlockEntity.hasContent] == false) stays null.
  List<Object?>? _contentOf(TextBlockEntity block) => block.hasContent
      ? [
          for (final segment in block.segments)
            <String, Object?>{
              'type': segment.extraFields['type'] as String? ?? 'text',
              'text': segment.text,
              for (final entry in segment.extraFields.entries)
                if (entry.key != 'type') entry.key: entry.value,
            },
        ]
      : null;

  /// Rebuilds the editor segments of a content value, preserving each
  /// inline's wire type and unknown fields (inverse of [_contentOf]).
  List<TextSegment> _segmentsOfContent(Object? content) => [
    for (final inline in (content as List<Object?>?) ?? const <Object?>[])
      if (inline is Map<String, Object?>) _segmentFromInline(inline),
  ];

  TextSegment _segmentFromInline(Map<String, Object?> inline) {
    final fields = Map<String, dynamic>.of(inline)..remove('text');
    final type = fields.remove('type') as String? ?? 'text';
    return TextSegment(text: inline['text'] as String? ?? '', extraFields: <String, dynamic>{'type': type, ...fields});
  }

  /// The stable wire block type of [blockId] from merge-state, for blocks a
  /// recovery re-creates (the branch state carries no type of its own).
  String _wireTypeOf(String blockId) {
    final block = _sync.mergeState.blocks[blockId];
    if (block != null && block.type.headKeys.length == 1) {
      final value = block.type.versions[block.type.headKeys.first]?.value;
      if (value is String && value.isNotEmpty) return value;
    }
    return 'paragraph';
  }

  /// Indices of blocks whose base sibling ranks already form a strictly
  /// increasing sequence in the current sibling order. Base ranks reflect the
  /// full saved order (orderKey, placement version transaction ID, capture
  /// order), so equal-key siblings keep their keys on a plain text edit, while
  /// an explicit swap of equal-key siblings marks the swapped block as moved.
  static List<int> _stationaryIndices(List<({String key, int rank})?> basePositions) {
    final tails = <int>[];
    final previous = List<int>.filled(basePositions.length, -1);
    for (var i = 0; i < basePositions.length; i++) {
      final pos = basePositions[i];
      if (pos == null) continue;
      var lo = 0;
      var hi = tails.length;
      while (lo < hi) {
        final mid = (lo + hi) ~/ 2;
        if (basePositions[tails[mid]]!.rank < pos.rank) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      if (lo > 0) previous[i] = tails[lo - 1];
      if (lo == tails.length) {
        tails.add(i);
      } else {
        tails[lo] = i;
      }
    }
    final result = <int>[];
    for (var i = tails.isEmpty ? -1 : tails.last; i != -1; i = previous[i]) {
      result.add(i);
    }
    return result.reversed.toList();
  }

  /// Deterministic, evenly spaced, strictly increasing keys for a sibling
  /// group when no key can be inserted (e.g. before `a`, between `a` and `aa`,
  /// or equal keys). Fixed-width base-26 encoding keeps lexicographic order
  /// equal to numeric order and leaves headroom for future inserts at any
  /// group size.
  static List<String> _balancedOrderKeys(int count) {
    if (count <= 0) return const [];
    var width = 2;
    var capacity = 26 * 26;
    while (capacity < (count + 1) * 16) {
      width++;
      capacity *= 26;
    }
    final result = <String>[];
    for (var i = 0; i < count; i++) {
      var value = ((i + 1) * capacity) ~/ (count + 1);
      final chars = List<String>.filled(width, 'a');
      for (var pos = width - 1; pos >= 0; pos--) {
        chars[pos] = FractionalOrderKeys.alphabet[value % 26];
        value ~/= 26;
      }
      result.add(chars.join());
    }
    return result;
  }

  List<BlockSaveState> _snapshotPage(PageEntity page, UnsavedEditorBranch branch) {
    final baseById = {for (final entry in branch.base) entry.blockId: entry};
    final result = <BlockSaveState>[];

    void walk(List<BlockEntity> siblings, String? parentId, String syncParentId) {
      final baseSiblings = <({BlockSaveBase base, int index})>[
        for (var i = 0; i < branch.base.length; i++)
          if (branch.base[i].parentId == syncParentId) (base: branch.base[i], index: i),
      ];
      baseSiblings.sort((a, b) {
        final keyA = a.base.orderKey;
        final keyB = b.base.orderKey;
        final byKey = keyA.isEmpty || keyB.isEmpty ? keyA.compareTo(keyB) : FractionalOrderKeys.compare(keyA, keyB);
        if (byKey != 0) return byKey;
        final txA = a.base.baseFor('placement').firstOrNull?.transactionId;
        final txB = b.base.baseFor('placement').firstOrNull?.transactionId;
        if (txA != null && txB != null) {
          final byTx = txA.compareTo(txB);
          if (byTx != 0) return byTx;
        }
        return a.index.compareTo(b.index);
      });
      final rankById = {for (var i = 0; i < baseSiblings.length; i++) baseSiblings[i].base.blockId: i};

      final basePositions = <({String key, int rank})?>[
        for (final sibling in siblings)
          if (baseById[sibling.id] case final base? when base.parentId == syncParentId && base.orderKey.isNotEmpty && rankById[sibling.id] != null)
            (key: base.orderKey, rank: rankById[sibling.id]!)
          else
            null,
      ];
      final baseKeys = [for (final pos in basePositions) pos?.key];
      final stationary = List<bool>.filled(siblings.length, false);
      for (final index in _stationaryIndices(basePositions)) {
        stationary[index] = true;
      }

      final resolvedKeys = List<String?>.filled(siblings.length, null);
      String? previousKey;
      var needsRebalance = false;
      for (var i = 0; i < siblings.length; i++) {
        if (stationary[i]) {
          resolvedKeys[i] = baseKeys[i];
          previousKey = baseKeys[i];
          continue;
        }
        String? nextStationaryKey;
        for (var j = i + 1; j < siblings.length; j++) {
          if (stationary[j]) {
            nextStationaryKey = baseKeys[j];
            break;
          }
        }
        try {
          final key = FractionalOrderKeys.between(previousKey, nextStationaryKey);
          resolvedKeys[i] = key;
          previousKey = key;
        } on OrderKeyException {
          needsRebalance = true;
          break;
        }
      }
      if (needsRebalance) {
        final balanced = _balancedOrderKeys(siblings.length);
        for (var i = 0; i < siblings.length; i++) {
          resolvedKeys[i] = balanced[i];
        }
      }

      for (var i = 0; i < siblings.length; i++) {
        final sibling = siblings[i];
        final orderKey = resolvedKeys[i]!;
        final base = baseById[sibling.id];
        if (sibling is TextBlockEntity) {
          result.add(
            BlockSaveState(
              blockId: sibling.id,
              type: sibling.wireType,
              content: _contentOf(sibling),
              props: sibling.props == null ? const {} : Map.of(sibling.props!),
              deletedProps: base == null
                  ? const {}
                  : {
                      for (final key in base.props.keys)
                        if (sibling.props == null || !sibling.props!.containsKey(key)) key,
                    },
              parentId: syncParentId,
              orderKey: orderKey,
            ),
          );
        } else {
          // An unsupported block kind the editor cannot interpret must keep
          // its saved state verbatim rather than dropping out of the snapshot
          // (which would be misread as a deletion).
          if (base == null) {
            throw StateError('unsupported block ${sibling.id} has no saved base to preserve');
          }
          result.add(BlockSaveState(blockId: sibling.id, type: base.type, content: base.content, props: base.props, parentId: syncParentId, orderKey: orderKey));
        }
        walk(sibling.children, sibling.id, sibling.id);
      }
    }

    walk(page.rootBlocks, null, page.id);
    return result;
  }

  void _scheduleBranchPersist(String pageId) {
    _branchTimers[pageId]?.cancel();
    _branchTimers[pageId] = Timer(_branchPersistDelay, () => _persistBranch(pageId));
  }

  Future<void> _persistBranch(String pageId, {UnsavedEditorBranch? expectedBranch}) async {
    _branchTimers.remove(pageId)?.cancel();
    final branch = _branches[pageId];
    final store = _sync.writerState;
    if (branch == null || store == null) return;
    if (expectedBranch != null && !identical(branch, expectedBranch)) return;
    try {
      final record = BranchWalRecord.fromEditorBranch(pageId, branch);
      store.saveBranch(record);
      if (identical(_branches[pageId], branch)) {
        _sync.restoredBranches[pageId] = record;
      }
    } on Object catch (error, stackTrace) {
      _log.severe('failed to persist the durable branch WAL for $pageId', error, stackTrace);
    }
  }

  /// Restores the durable unsaved branch of a freshly opened page into its
  /// in-memory model and the live branch map. Runs inside [PageSystem.loadPage]
  /// before pageOpened is published.
  Future<void> _recoverBranch(String pageId) async {
    _saveStates.putIfAbsent(pageId, () => ValueNotifier(const PageSaveInfo()));
    final failure = _sync.restoredBranchFailures.where((entry) => entry.branchId == pageId).firstOrNull;
    if (failure != null) {
      _blockRecovery(
        pageId,
        'The durable edits of this page could not be decoded (${failure.error}). They stay preserved in the local writer state; keep the current page and stop protecting the blocked edits to save again.',
      );
      return;
    }
    final record = _sync.restoredBranches[pageId];
    if (record == null) {
      // No unsaved edits: register the save-state and a fresh base capture
      // happens lazily on the first action.
      _branches.remove(pageId);
      return;
    }
    try {
      final branch = record.toEditorBranch();
      _applyBranchToModel(pageId, record);
      _branches[pageId] = branch;
      _branchGenerations[pageId] = (_branchGenerations[pageId] ?? 0) + 1;
      _branchRevisions[pageId] = (_branchRevisions[pageId] ?? 0) + 1;
      markDirty(pageId);
    } on Object catch (error, stackTrace) {
      _log.severe('failed to restore the durable branch of $pageId', error, stackTrace);
      _blockRecovery(pageId, 'The durable edits of this page could not be restored: $error. They stay preserved in the local writer state.');
    }
  }

  /// Replays a restored branch onto the saved page model: current states
  /// replace block contents and every base block missing from current leaves
  /// the tree. Deletes come from the base-current diff plus any explicit
  /// record deletes so a deleted block never resurrects on replay. Created IDs
  /// come from the record; replay generates no identities.
  void _applyBranchToModel(String pageId, BranchWalRecord record) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    // Apply deletions before rebuilding the tree parent-first.
    final deleted = _deletedIds(record.base, record.current, const {}).followedBy([for (final delete in record.deletes) delete.blockId]);
    for (final blockId in deleted) {
      if (page.blocks.containsKey(blockId)) {
        page.removeBlock(blockId);
      }
    }

    // BranchWalRecord sorts current states by blockId, so children can precede
    // parents; reuse existing entities when structural fields are unchanged.
    final currentById = {for (final state in record.current) state.blockId: state};
    final existingById = Map<String, BlockEntity>.of(page.blocks);
    for (final block in existingById.values) {
      if (block is TextBlockEntity) {
        block.children.clear();
      } else {
        // A non-text block keeps opaque descendants that have no saved state
        // in the record; only re-indexed children are re-attached below.
        block.children.removeWhere((child) => currentById.containsKey(child.id));
      }
    }
    page.rootBlocks.clear();
    page.blocks.clear();

    final byParent = <String, List<BlockSaveState>>{};
    for (final state in record.current) {
      final parentKey = state.parentId ?? pageId;
      byParent.putIfAbsent(parentKey, () => []).add(state);
    }
    for (final siblings in byParent.values) {
      siblings.sort((a, b) {
        if (a.orderKey.isEmpty || b.orderKey.isEmpty) return a.orderKey.compareTo(b.orderKey);
        final byKey = FractionalOrderKeys.compare(a.orderKey, b.orderKey);
        return byKey != 0 ? byKey : a.blockId.compareTo(b.blockId);
      });
    }

    final attached = <String>{};
    void attach(String parentKey, String? editorParentId, List<BlockEntity> target) {
      for (final state in byParent[parentKey] ?? const <BlockSaveState>[]) {
        if (!attached.add(state.blockId)) continue;
        final existing = existingById.remove(state.blockId);
        if (existing != null && existing is! TextBlockEntity) {
          target.add(existing);
          page.blocks[existing.id] = existing;
          attach(state.blockId, existing.id, existing.children);
          continue;
        }
        final hasContent = state.content != null;
        final segments = _segmentsOfContent(state.content);
        final normalizedSegments = segments.isEmpty ? [const TextSegment(text: '')] : segments;
        final props = state.props.isEmpty ? null : Map<String, Object?>.of(state.props);
        final wireType = state.type.isNotEmpty ? state.type : _wireTypeOf(state.blockId);
        final TextBlockEntity block;
        if (existing is TextBlockEntity &&
            existing.hasContent == hasContent &&
            existing.wireType == wireType &&
            existing.parentId == editorParentId &&
            jsonDeepEquals(existing.props, props)) {
          existing.segments.replaceRange(0, existing.segments.length, normalizedSegments);
          block = existing;
        } else {
          existing?.dispose();
          block = TextBlockEntity(id: state.blockId, parentId: editorParentId, segments: normalizedSegments, props: props, wireType: wireType, hasContent: hasContent);
        }
        target.add(block);
        page.blocks[block.id] = block;
        attach(state.blockId, block.id, block.children);
      }
    }

    attach(pageId, null, page.rootBlocks);
    for (final orphaned in existingById.values) {
      if (!page.blocks.containsKey(orphaned.id)) orphaned.dispose();
    }
    page.notifyStructureChanged();
  }

  /// The deleted block IDs of a base-current diff: every saved block missing
  /// from current and not in [createdIds], sorted (each block is retired by
  /// its own independent delete change, §4). Blocks in [createdIds] never
  /// entered the journal (created then deleted again) and are not deletions.
  List<String> _deletedIds(List<BlockSaveBase> base, List<BlockSaveState> current, Set<String> createdIds) {
    final currentIds = {for (final state in current) state.blockId};
    final missing = [
      for (final entry in base)
        if (!currentIds.contains(entry.blockId) && !createdIds.contains(entry.blockId)) entry.blockId,
    ]..sort();
    return missing;
  }

  void _blockRecovery(String pageId, String message) {
    _branchRecoveryBlocked.add(pageId);
    final notifier = _saveStates[pageId];
    if (notifier == null) return;
    notifier.value = notifier.value.copyWith(state: PageSaveState.error, lastError: message, recoveryBlocked: true);
  }

  /// Explicit resolution for a page whose branch recovery is blocked: stops
  /// protecting the blocked state (saves become allowed again) while the
  /// durable rows stay untouched in writer state — nothing is deleted.
  ///
  /// Throws [StateError] when recovery is not blocked for [pageId].
  Future<void> unblockBranchRecovery(String pageId) async {
    if (!_branchRecoveryBlocked.contains(pageId)) {
      throw StateError('branch recovery is not blocked for $pageId');
    }
    _branchRecoveryBlocked.remove(pageId);
    final notifier = _saveStates[pageId];
    if (notifier != null) {
      notifier.value = notifier.value.copyWith(
        state: PageSaveState.clean,
        lastError: 'The blocked durable edits stay preserved in the local writer state; saving now writes the current page content without them.',
        recoveryBlocked: false,
      );
    }
  }

  // ------------------------------------------------------------------ save

  void markDirty(String pageId) {
    final notifier = _saveStates[pageId];
    if (notifier == null) return;
    notifier.value = notifier.value.copyWith(state: PageSaveState.dirty);
  }

  Future<void> savePage(String pageId) => savePages([pageId]);

  /// Saves every dirty open page as ONE vault-wide transaction (§7): a single
  /// seq, a single seal, an atomic affected set. Pages without real changes
  /// contribute no changes and no new versions.
  Future<void> saveAll() => savePages(_saveStates.entries.where((entry) => entry.value.value.state == PageSaveState.dirty).map((entry) => entry.key).toList());

  Future<void> savePages(List<String> pageIds) async {
    final run = _saveChain.then((_) => _savePagesNow(pageIds));
    _saveChain = run.then((_) {}, onError: (_) {});
    return run;
  }

  bool _isCurrentSaveSession(String pageId, _PageSaveSession session) =>
      identical(_pageSystem.openPages[pageId], session.page) && identical(_branches[pageId], session.branch) && identical(_saveStates[pageId], session.notifier);

  Future<void> _savePagesNow(List<String> pageIds) async {
    final dirty = pageIds.where((id) => _saveStates[id]?.value.state == PageSaveState.dirty || _branches.containsKey(id)).toList();
    if (dirty.isEmpty) return;
    final saveNotifiers = <String, ValueNotifier<PageSaveInfo>>{};
    for (final pageId in dirty) {
      final notifier = saveStateOf(pageId);
      saveNotifiers[pageId] = notifier;
      if (_branchRecoveryBlocked.contains(pageId)) {
        notifier.value = notifier.value.copyWith(
          state: PageSaveState.error,
          lastError:
              'Save refused: durable edits from before a crash were not recovered into this page and stay preserved in the local writer state. Use the banner action to stop protecting them, then save again.',
          recoveryBlocked: true,
        );
        continue;
      }
      notifier.value = notifier.value.copyWith(state: PageSaveState.saving);
    }

    try {
      final store = _sync.writerState;
      final streamId = _sync.ownStreamId;
      if (store == null || streamId == null) {
        throw StateError('the storage runtime is not bound to a vault');
      }
      final txId = TransactionId(streamId, store.ownHead.lastSeq + 1);

      final base = <BlockSaveBase>[];
      final current = <BlockSaveState>[];
      final created = <String>{};
      final deletes = <DeleteIntent>[];
      final savedPages = <String>[];
      final builtBranches = <String, UnsavedEditorBranch>{};
      final sessions = <String, _PageSaveSession>{};

      for (final pageId in dirty) {
        if (_branchRecoveryBlocked.contains(pageId)) continue;
        final branch = _branches.putIfAbsent(pageId, () => _captureBranch(pageId));
        final page = _pageSystem.openPages[pageId];
        // SNAPSHOT BOUNDARY: this is the exact editor state the transaction
        // covers. Edits dispatched AFTER this point stay in the live model
        // and the branch WAL; they are never part of this transaction.
        final live = page != null ? _snapshotPage(page, branch) : branch.current;
        builtBranches[pageId] = branch;
        sessions[pageId] = _PageSaveSession(
          page: page,
          branch: branch,
          notifier: saveNotifiers[pageId],
          generation: _branchGenerations[pageId] ?? 0,
          revision: _branchRevisions[pageId] ?? 0,
        );

        final liveIds = {for (final state in live) state.blockId};
        // A created block that was deleted again never enters the journal.
        final createdAlive = branch.createdBlockIds.where(liveIds.contains).toSet();

        for (final id in _deletedIds(branch.base, live, createdAlive)) {
          deletes.add(DeleteIntent(blockId: id, base: branch.base.firstWhere((b) => b.blockId == id).baseFor('placement')));
        }

        base.addAll(branch.base);
        current.addAll(live);
        created.addAll(createdAlive);
        savedPages.add(pageId);
      }

      if (savedPages.isEmpty) return;

      final builder = SaveTransactionBuilder(schemas: _sync.mergeState.schemas);
      final changes = builder.buildChanges(txId: txId, base: base, current: current, createdBlockIds: created, deletes: deletes);

      if (changes.isEmpty) {
        // Nothing actually changed relative to the base: drop the branch and
        // report clean without touching the journal.
        for (final pageId in savedPages) {
          if (!_isCurrentSaveSession(pageId, sessions[pageId]!)) continue;
          await _finishCleanSave(pageId);
        }
        return;
      }

      final affected = {for (final change in changes) change.blockId}.toList()..sort();
      await _sync.publishSave(changes: changes, affectedBlockIds: affected, txId: txId);

      // Full §12 success (markComplete has run). Re-base each saved page on
      // the merged state. Edits dispatched after the snapshot boundary stay
      // dirty above the fresh base with their branch WAL; clean pages have
      // their durable branch removed so restart replays nothing.
      final schemas = _sync.mergeState.schemas;
      for (final pageId in savedPages) {
        final session = sessions[pageId]!;
        if (!_isCurrentSaveSession(pageId, session)) {
          // A newer editing session was created (close + reopen) during the
          // await: its branch, WAL, and notifier belong to that session even
          // if it has since been closed again.
          if ((_branchGenerations[pageId] ?? 0) != session.generation) continue;
          // An edit after the snapshot (flushed on close or by the debounce)
          // advanced the branch revision: the durable WAL now holds edits
          // beyond this transaction and must stay recoverable.
          if ((_branchRevisions[pageId] ?? 0) != session.revision) continue;
          // Closed during the save with no intervening edits and never
          // reopened: closing is NOT an editor delete. Drop the covered WAL.
          if (_pageSystem.openPages[pageId] == null && _branches[pageId] == null) {
            try {
              store.deleteBranch(pageId);
              _sync.restoredBranches.remove(pageId);
            } on Object catch (error) {
              _log.warning('failed to drop the durable branch of $pageId closed during its save', error);
            }
          }
          continue;
        }
        final notifier = _saveStates[pageId];
        try {
          final page = _pageSystem.openPages[pageId];
          if (page == null) {
            // Closed while the save was in flight without being reopened:
            // closing is NOT an editor delete. The save fully completed, so
            // drop the covered branch WITHOUT re-basing through an empty
            // current — that would fabricate a whole-page deletion (a
            // rejected delete change poisoning the outbox forever).
            _branches.remove(pageId);
            try {
              store.deleteBranch(pageId);
              _sync.restoredBranches.remove(pageId);
            } on Object catch (error) {
              _log.warning('failed to drop the durable branch of $pageId closed during its save', error);
            }
            continue;
          }
          final built = builtBranches[pageId];
          final freshBase = _captureBranch(pageId);
          final after = _snapshotPage(page, freshBase);
          final liveIds = {for (final state in after) state.blockId};
          final freshBaseIds = {for (final entry in freshBase.base) entry.blockId};
          // A created block that THIS save persisted is now ordinary saved
          // state: only creations still unknown to merge-state keep their
          // creation flag (else the next save would re-create them).
          final stillCreated = (built?.createdBlockIds ?? const <String>{}).where((id) => liveIds.contains(id) && !freshBaseIds.contains(id)).toSet();
          final afterDeletes = _deletedIds(freshBase.base, after, stillCreated);
          final newBranch = UnsavedEditorBranch(base: freshBase.base)
            ..current.addAll(after)
            ..createdBlockIds.addAll(stillCreated)
            ..deletes.addAll([for (final id in afterDeletes) DeleteIntent(blockId: id, base: freshBase.base.firstWhere((b) => b.blockId == id).baseFor('placement'))]);
          _branches[pageId] = newBranch;

          // Probe: does anything remain above the fresh base? The probe's
          // version IDs are discarded; only emptiness matters.
          final remaining = SaveTransactionBuilder(schemas: schemas).buildChanges(
            txId: TransactionId(streamId, store.ownHead.lastSeq + 1),
            base: newBranch.base,
            current: newBranch.current,
            createdBlockIds: newBranch.createdBlockIds,
            deletes: newBranch.deletes,
          );
          if (remaining.isEmpty) {
            try {
              store.deleteBranch(pageId);
              _sync.restoredBranches.remove(pageId);
            } on Object catch (error) {
              _log.warning('failed to drop the durable branch of $pageId after a completed save', error);
            }
            // A clean page must not look like it has unsaved edits: with a
            // live in-memory branch every remote round would skip it forever.
            _branches.remove(pageId);
            if (notifier != null && _saveStates[pageId] == notifier) {
              notifier.value = PageSaveInfo(state: PageSaveState.clean, lastSaved: DateTime.now());
            }
          } else {
            // Edits made during the save: keep them dirty and durable.
            try {
              final record = BranchWalRecord.fromEditorBranch(pageId, newBranch);
              store.saveBranch(record);
              _sync.restoredBranches[pageId] = record;
            } on Object catch (error, stackTrace) {
              _log.severe('failed to persist the during-save edits of $pageId', error, stackTrace);
            }
            if (notifier != null && _saveStates[pageId] == notifier) {
              notifier.value = notifier.value.copyWith(state: PageSaveState.dirty);
            }
          }
        } on Object catch (error) {
          // The save is durable; the re-base failed (e.g. a brand-new remote
          // conflict landed mid-save). Keep the page dirty so the next save
          // reconciles — never report clean without a valid base, and never
          // drop the WAL that may hold edits made during the save.
          _log.warning('save of $pageId completed but the editor base could not be re-captured: $error');
          if (notifier != null && _saveStates[pageId] == notifier && notifier.value.state == PageSaveState.saving) {
            notifier.value = notifier.value.copyWith(state: PageSaveState.dirty);
          }
        }
      }
    } catch (error) {
      for (final pageId in dirty) {
        final notifier = _saveStates[pageId];
        if (notifier == null || !identical(notifier, saveNotifiers[pageId])) continue;
        if (notifier.value.state == PageSaveState.saving) {
          final recoveryNote = _sync.recoveryPending.value ? ' The journal part of the save is durable; the app will finish it automatically after a restart.' : '';
          notifier.value = notifier.value.copyWith(state: PageSaveState.error, lastError: '$error$recoveryNote');
        }
      }
      rethrow;
    }
  }

  Future<void> _finishCleanSave(String pageId) async {
    final store = _sync.writerState;
    if (store != null) {
      try {
        store.deleteBranch(pageId);
        _sync.restoredBranches.remove(pageId);
      } on Object catch (error) {
        _log.warning('failed to drop the durable branch of $pageId after a no-change save', error);
      }
    }
    _branches.remove(pageId);
    final notifier = _saveStates[pageId];
    if (notifier != null) {
      notifier.value = PageSaveInfo(state: PageSaveState.clean, lastSaved: DateTime.now());
    }
  }

  // -------------------------------------------------------- remote changes

  void _onChanges(VaultChangesEvent event) {
    unawaited(_applyRemoteChanges(event));
  }

  Future<void> _applyRemoteChanges(VaultChangesEvent event) async {
    // Provably retired page roots are no longer readable. A clean open
    // page closes; a page with unsaved edits keeps them (never rebased, no
    // data loss either way) and stays open as the explicit state.
    for (final pageId in event.removedPageIds) {
      final page = _pageSystem.openPages[pageId];
      if (page == null) continue;
      final hasBranch = _branches[pageId]?.current.isNotEmpty ?? false;
      if (hasBranch) continue;
      _pageSystem.closePage(pageId);
    }
    for (final pageId in event.affectedPageIds) {
      final notifier = _saveStates[pageId];
      final state = notifier?.value.state ?? PageSaveState.clean;
      final hasBranch = _branches[pageId]?.current.isNotEmpty ?? false;
      if (state == PageSaveState.error || hasBranch || state == PageSaveState.saving) {
        // Unsaved edits are never rebased: the page keeps its original base
        // and its branch; the save later merges per the field policies. A
        // blocked/error page is never touched either.
        continue;
      }
      final page = _pageSystem.openPages[pageId];
      if (page == null) continue;
      try {
        await _pageSystem.adoptSyncedRevision(pageId);
      } on Object catch (error) {
        _log.warning('open page $pageId could not adopt the synced revision', error);
      }
    }
  }

  // -------------------------------------------------------- page lifecycle

  void _onPageClosed(String pageId) {
    // Flush the durable WAL (the branch stays recoverable after a restart).
    final closingBranch = _branches[pageId];
    if (closingBranch != null) {
      unawaited(_persistBranch(pageId, expectedBranch: closingBranch));
    }
    _branchTimers.remove(pageId)?.cancel();
    _branches.remove(pageId);
    _branchRecoveryBlocked.remove(pageId);
    _saveStates[pageId]?.dispose();
    _saveStates.remove(pageId);
  }

  void _onPageCreated(String pageId) {
    _saveStates.putIfAbsent(pageId, () => ValueNotifier(const PageSaveInfo()));
  }

  void _onVaultChanged() {
    final vault = _vaultSystem.currentVault.value;
    // removeListener is idempotent: never accumulate action listeners when
    // the vault changes non-null -> non-null (rollback/rebind flows).
    _pageSystem.actionDispatcher.removeListener(_onAction);
    if (vault != null) {
      _pageSystem.actionDispatcher.addListener(_onAction);
    } else {
      for (final pageId in _saveStates.keys.toList()) {
        _branchTimers[pageId]?.cancel();
        _saveStates[pageId]?.dispose();
      }
      _saveStates.clear();
      _branches.clear();
      _branchGenerations.clear();
      _branchRevisions.clear();
      _branchRecoveryBlocked.clear();
    }
  }

  void _onClosing(ClosingEvent event) {
    // Make every dirty branch durable before the vault goes away.
    event.waitFor(_flushAllBranches());
  }

  Future<void> _flushAllBranches() async {
    for (final pageId in _branches.keys.toList()) {
      final branch = _branches[pageId];
      if (branch == null) continue;
      await _persistBranch(pageId, expectedBranch: branch);
    }
  }

  Future<void> dispose() async {
    await _pageClosedSub?.cancel();
    await _pageCreatedSub?.cancel();
    await _changesSub?.cancel();
    await _closingSub?.cancel();
    if (_pageSystem.pageRecoveryHandler == _recoverBranch) {
      _pageSystem.pageRecoveryHandler = null;
    }
    _vaultSystem.currentVault.removeListener(_onVaultChanged);
    _pageSystem.actionDispatcher.removeListener(_onAction);
    for (final timer in _branchTimers.values) {
      timer.cancel();
    }
    _branchTimers.clear();
    for (final notifier in _saveStates.values) {
      notifier.dispose();
    }
    _saveStates.clear();
    _branches.clear();
    _branchGenerations.clear();
    _branchRevisions.clear();
    _branchRecoveryBlocked.clear();
  }
}
