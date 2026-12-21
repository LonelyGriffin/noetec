// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/json_values.dart';
import 'package:noetec/entity/page/schema/page_block.dart';

/// An immutable page snapshot assembled from verified merge-state at the
/// engine-to-editor boundary.
///
/// A page is logically a block of `type=page`; [pageId] is that root block's
/// ID. [rootProps] holds the resolved root properties (such as `title`).
/// [blocks] holds the live descendants in document preorder, excluding the
/// root. Unknown envelope members are retained in [extension].
final class MaterializedPage {
  /// Envelope members owned by the page schema; [extension] must not use
  /// these keys.
  static const Set<String> knownEnvelopeMembers = {'format', 'version', 'id', 'props', 'blocks'};

  MaterializedPage({required this.pageId, Map<String, Object?>? rootProps, List<PageBlock>? blocks, Map<String, Object?> extension = const {}})
    : rootProps = rootProps == null ? const {} : Map.unmodifiable(rootProps),
      blocks = List.unmodifiable(blocks ?? const []),
      extension = Map.unmodifiable(extension) {
    if (pageId.isEmpty) {
      throw ArgumentError.value(pageId, 'pageId', 'must not be empty');
    }
    final title = this.rootProps['title'];
    if (title != null && title is! String) {
      throw ArgumentError.value(title, 'rootProps[title]', 'must be a string or null');
    }
    final collision = extension.keys.where(knownEnvelopeMembers.contains).toList();
    if (collision.isNotEmpty) {
      throw ArgumentError.value(extension, 'extension', 'uses known envelope members as extension keys: $collision');
    }
  }

  final String pageId;

  /// Resolved properties of the page root block (`title` and extension keys).
  final Map<String, Object?> rootProps;

  /// Live descendant blocks in document preorder; never contains the root.
  final List<PageBlock> blocks;

  /// Unknown envelope members, preserved verbatim.
  final Map<String, Object?> extension;

  /// Current display title, or `null` when the page has no `title` property.
  String? get title => rootProps['title'] as String?;

  PageBlock? blockById(String blockId) {
    for (final block in blocks) {
      if (block.id == blockId) return block;
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MaterializedPage &&
          other.pageId == pageId &&
          jsonDeepEquals(other.rootProps, rootProps) &&
          _blockListEquals(other.blocks, blocks) &&
          jsonDeepEquals(other.extension, extension));

  @override
  int get hashCode => Object.hash(pageId, jsonDeepHash(rootProps), jsonDeepHash(extension), Object.hashAll(blocks));

  @override
  String toString() => 'MaterializedPage(pageId: $pageId, blocks: ${blocks.length})';
}

bool _blockListEquals(List<PageBlock> a, List<PageBlock> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
