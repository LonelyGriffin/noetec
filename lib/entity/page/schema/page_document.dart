// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/service/json_values.dart';

/// The page root block and its descendants: the domain shape of one
/// `*.noetec.json` page projection (docs/contracts/page-file-format-v4.md §2).
///
/// A page is logically a block of `type=page`; [pageId] is that root block's
/// ID and never depends on the page's path or filename. [props] holds page
/// properties such as `title`. [blocks] holds the descendant blocks in the
/// order given by the caller or source document; the canonical writer emits
/// them in document preorder derived from `parent` links and sibling order.
/// Unknown envelope members are retained in [extension].
class PageDocument {
  /// Envelope members owned by the page schema; [extension] must not use
  /// these keys.
  static const Set<String> knownEnvelopeMembers = {'format', 'version', 'id', 'props', 'blocks'};

  PageDocument({required this.pageId, Map<String, Object?>? props, List<PageBlock>? blocks, Map<String, Object?> extension = const {}})
    : props = props == null ? null : Map.unmodifiable(props),
      blocks = List.unmodifiable(blocks ?? const []),
      extension = Map.unmodifiable(extension) {
    if (pageId.isEmpty) {
      throw ArgumentError.value(pageId, 'pageId', 'must not be empty');
    }
    final title = this.props?['title'];
    if (title != null && title is! String) {
      throw ArgumentError.value(title, 'props[title]', 'must be a string or null');
    }
    final collision = extension.keys.where(knownEnvelopeMembers.contains).toList();
    if (collision.isNotEmpty) {
      throw ArgumentError.value(extension, 'extension', 'uses known envelope members as extension keys: $collision');
    }
  }

  final String pageId;

  /// Page properties (`title` and extension property keys); `null` means
  /// the envelope member is absent.
  final Map<String, Object?>? props;

  /// Descendant blocks; the page root itself is not repeated here.
  final List<PageBlock> blocks;

  /// Unknown envelope members, preserved verbatim.
  final Map<String, Object?> extension;

  /// Current display title, or `null` when the page has no `title` property.
  String? get title => props?['title'] as String?;

  PageBlock? blockById(String blockId) {
    for (final block in blocks) {
      if (block.id == blockId) return block;
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PageDocument &&
          other.pageId == pageId &&
          jsonDeepEquals(other.props, props) &&
          _blockListEquals(other.blocks, blocks) &&
          jsonDeepEquals(other.extension, extension));

  @override
  int get hashCode => Object.hash(pageId, jsonDeepHash(props), jsonDeepHash(extension), Object.hashAll(blocks));

  @override
  String toString() => 'PageDocument(pageId: $pageId, blocks: ${blocks.length})';
}

bool _blockListEquals(List<PageBlock> a, List<PageBlock> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
