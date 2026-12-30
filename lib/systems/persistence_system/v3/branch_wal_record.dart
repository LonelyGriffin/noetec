// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Durable WAL record of one unsaved editing branch in writer state
// (decisions-rationale.md §Local writer state and rebuildable index, openspec/reference/sync-transactions-v3.md §12).
// Immutable and order-stable so canonical serialization
// (branch_wal_codec.dart) is byte-deterministic: created block IDs, original
// base versions, deletedProps, and staged deletes are all part of the record,
// so replay reproduces the original session's identities and save changes.

import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';

/// The durable form of one unsaved editing branch. Lists are sorted and
/// unmodifiable so equal branch content always serializes to equal bytes.
final class BranchWalRecord {
  BranchWalRecord({
    required this.branchId,
    required List<BlockSaveBase> base,
    required List<BlockSaveState> current,
    Set<String> createdBlockIds = const {},
    List<DeleteIntent> deletes = const [],
  }) : base = _sortedByBlockId(base, (entry) => entry.blockId),
       current = _sortedByBlockId(current, (entry) => entry.blockId),
       createdBlockIds = List.unmodifiable(createdBlockIds.toList()..sort()),
       deletes = _sortedByBlockId(deletes, (entry) => entry.blockId);

  static List<T> _sortedByBlockId<T>(List<T> items, String Function(T entry) idOf) {
    final sorted = [...items]..sort((a, b) => idOf(a).compareTo(idOf(b)));
    return List.unmodifiable(sorted);
  }

  /// Stable branch identity (editor session / page scope, chosen by the
  /// caller; one row set per branch in the writer-state database).
  final String branchId;

  /// The save base captured when editing started; never rebased.
  final List<BlockSaveBase> base;

  /// The current editor state above [base].
  final List<BlockSaveState> current;

  /// Every block ID created by editor actions, sorted.
  final List<String> createdBlockIds;

  /// Explicit deletions staged by the editor, sorted by block ID.
  final List<DeleteIntent> deletes;

  /// Rebuilds the live editing branch from this durable record. Pass [builder]
  /// configured with the vault's BlockSchemaRegistry so a later save() applies
  /// the vault's property policies (LWW/conversion/reference handling)
  /// instead of the standard registry; omit it for branches whose fields use
  /// only the standard schemas.
  UnsavedEditorBranch toEditorBranch({SaveTransactionBuilder? builder}) {
    final branch = builder != null ? UnsavedEditorBranch(base: base, builder: builder) : UnsavedEditorBranch(base: base);
    branch.current.addAll(current);
    branch.createdBlockIds.addAll(createdBlockIds);
    branch.deletes.addAll(deletes);
    return branch;
  }

  /// Restores a record from a live [branch], capturing its current state.
  factory BranchWalRecord.fromEditorBranch(String branchId, UnsavedEditorBranch branch) {
    return BranchWalRecord(branchId: branchId, base: branch.base, current: branch.current, createdBlockIds: branch.createdBlockIds, deletes: branch.deletes);
  }
}
