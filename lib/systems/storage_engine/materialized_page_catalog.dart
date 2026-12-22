// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/schema/materialized_page.dart';
import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/storage_engine/page_materializer.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

/// Read-only page catalog and affected-page computation over materialized
/// [MergeState]. Stateless: the caller supplies the readable state so a
/// coverage-gap preserved snapshot is never mixed with the live state.
final class MaterializedPageCatalog {
  final PageMaterializer _materializer = PageMaterializer();

  List<MaterializedPage> listPages(MergeState state) => [for (final root in _materializer.pageRootIds(state)) _materializer.materializePage(state, root)!];

  MaterializedPage? readPage(MergeState state, String pageId) {
    final block = state.blocks[pageId];
    if (block == null || block.retired || block.identityConflicted || !isPageBlock(state, pageId)) return null;
    return _materializer.materializePage(state, pageId);
  }

  bool isPageBlock(MergeState state, String blockId) {
    final block = state.blocks[blockId];
    if (block == null || block.type.headKeys.length != 1) return false;
    return block.type.versions[block.type.headKeys.single]?.value == 'page';
  }

  Set<String> preMergeOwningPages(MergeState state, SyncTransaction tx) => {
    for (final change in tx.changes)
      if (state.blocks.containsKey(change.blockId)) ?owningPageId(state, change.blockId),
  };

  /// Owning pages after a local merge, including the source pages captured
  /// before the merge (a cross-page move leaves no source link post-merge).
  Set<String> affectedPages(MergeState state, SyncTransaction tx, Set<String> preMergeOwningPages) {
    final pages = <String>{...preMergeOwningPages};
    for (final change in tx.changes) {
      if (isPageBlock(state, change.blockId)) pages.add(change.blockId);
      final pageId = owningPageId(state, change.blockId);
      if (pageId != null) pages.add(pageId);
    }
    return pages;
  }

  /// Page roots touched by an applied remote round without cloning merge-state:
  /// every changed block contributes its post-merge owning page, and every
  /// structural change contributes the owning pages of its superseded placement
  /// parents (retained in merge-state), covering cross-page move sources.
  Set<String> affectedPagesForApplied(MergeState state, List<SyncTransaction> applied) {
    final pages = <String>{};
    for (final tx in applied) {
      for (final change in tx.changes) {
        if (isPageBlock(state, change.blockId)) pages.add(change.blockId);
        final currentPage = owningPageId(state, change.blockId);
        if (currentPage != null) pages.add(currentPage);
        final List<ValueVersionId>? base = switch (change) {
          PlacementChange(:final base) => base,
          ResolveStructureChange(:final base) => base,
          _ => null,
        };
        if (base == null) continue;
        final placement = state.blocks[change.blockId]?.placement;
        if (placement == null) continue;
        for (final version in base) {
          final record = placement.versions[version.canonical];
          if (record == null) continue;
          final previousParent = (record.value as Map<String, Object?>)['parent'] as String?;
          if (previousParent == null) {
            if (isPageBlock(state, change.blockId)) pages.add(change.blockId);
          } else {
            final previousPage = owningPageId(state, previousParent);
            if (previousPage != null) pages.add(previousPage);
          }
        }
      }
    }
    return pages;
  }

  Set<String> removedPages(MergeState state, Iterable<String> pageIds) => {
    for (final id in pageIds)
      if (state.blocks[id]?.retired ?? false) id,
  };

  Set<String> retiredPageIds(MergeState state) => state.blocks.keys.where((id) => isPageBlock(state, id) && state.blocks[id]!.retired).toSet();

  String nextRootOrderKey(MergeState state) {
    final orders = <String>[];
    for (final root in _materializer.pageRootIds(state)) {
      orders.add(state.displayedPlacement(root)?.order ?? FractionalOrderKeys.first());
    }
    orders.sort(FractionalOrderKeys.compare);
    return FractionalOrderKeys.between(orders.isEmpty ? null : orders.last, null);
  }

  static String? owningPageId(MergeState state, String blockId) {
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
}
