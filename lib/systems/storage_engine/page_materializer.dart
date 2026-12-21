// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/materialized_page.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

/// Materializes immutable page snapshots from merge-state. The merge-state
/// (and the verified journal behind it) is authoritative. Conflicted or
/// isolated blocks are not part of the displayed page until their explicit
/// resolution transaction lands in merge-state.
class PageMaterializer {
  PageMaterializer({MergeEngine? engine}) : _engine = engine ?? MergeEngine();

  final MergeEngine _engine;

  /// The current page root IDs (live `type == 'page'` blocks at the virtual
  /// vault root), sorted by block ID for determinism.
  List<String> pageRootIds(MergeState state) {
    final roots = _engine.orderedChildren(state, null).where((id) => _typeOf(state, id) == 'page').toList()..sort();
    return roots;
  }

  /// The materialized page: the root's properties plus every live descendant
  /// in document preorder. Returns `null` when [pageId] is not a known block.
  MaterializedPage? materializePage(MergeState state, String pageId) {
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
          // In the materialized page envelope (§4), a direct child of the
          // page root carries a null parent; only deeper descendants
          // reference another block of the same page.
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
    return MaterializedPage(pageId: pageId, rootProps: rootProps, blocks: blocks);
  }

  String? _typeOf(MergeState state, String blockId) => _singleValue(state, blockId, 'type') as String?;

  Object? _singleValue(MergeState state, String blockId, String field) {
    final block = state.blocks[blockId];
    if (block == null) return null;
    final fieldState = switch (field) {
      'type' => block.type,
      'content' => block.content,
      _ => block.props[field.substring('props.'.length)],
    };
    if (fieldState == null || fieldState.headKeys.length != 1) return null;
    return fieldState.versions[fieldState.headKeys.first]?.value;
  }

  Map<String, Object?> _resolvedProps(MergeState state, String blockId) {
    final block = state.blocks[blockId];
    if (block == null) return const {};
    final result = <String, Object?>{};
    for (final entry in block.props.entries) {
      final fieldState = entry.value;
      if (fieldState.headKeys.length != 1) continue;
      final value = fieldState.versions[fieldState.headKeys.first]?.value;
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
