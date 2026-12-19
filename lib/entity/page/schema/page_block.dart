// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/service/json_values.dart';

/// A typed block of the shared block schema
/// (docs/contracts/page-file-format-v4.md §4, §5; STORAGE_REDESIGN_PLAN.md §5).
/// The same shape is used by the page v4 projection and future sync payloads.
///
/// Structural placement is [parentId]: `null` means a direct child of the
/// page root block, otherwise the value is the ID of another block in the
/// same page. Sibling order is not stored on the block; it is defined by the
/// order of blocks inside the owning [PageDocument].
///
/// View-specific placement (e.g. a board position scoped to a view) and any
/// other member this version does not interpret live in [extension] as typed
/// JSON and are preserved verbatim through a read/write cycle.
class PageBlock {
  /// Members owned by the block schema; [extension] must not use these keys.
  static const Set<String> knownMembers = {'id', 'type', 'parent', 'props', 'segments'};

  PageBlock({
    required this.id,
    required this.type,
    this.parentId,
    this.parentPresent = true,
    Map<String, Object?>? props,
    List<InlineValue>? segments,
    Map<String, Object?> extension = const {},
  }) : props = props == null ? null : Map.unmodifiable(props),
       segments = segments == null ? null : List.unmodifiable(segments),
       extension = Map.unmodifiable(extension) {
    if (id.isEmpty) {
      throw ArgumentError.value(id, 'id', 'must not be empty');
    }
    if (type.isEmpty) {
      throw ArgumentError.value(type, 'type', 'must not be empty');
    }
    if (parentId != null && !parentPresent) {
      throw ArgumentError.value(parentPresent, 'parentPresent', 'must be true when parentId is set');
    }
    final collision = extension.keys.where(knownMembers.contains).toList();
    if (collision.isNotEmpty) {
      throw ArgumentError.value(extension, 'extension', 'uses known block members as extension keys: $collision');
    }
  }

  final String id;
  final String type;

  /// Structural parent; `null` denotes a direct child of the page root.
  final String? parentId;

  /// Whether the `parent` member was present in the source document. New
  /// blocks default to `true` so the canonical writer always emits the
  /// member; a block read from a document without `parent` stays absent
  /// through a read/write cycle instead of gaining a present null.
  final bool parentPresent;

  /// Semantic and technical properties; `null` means the member is absent.
  final Map<String, Object?>? props;

  /// Ordered rich-text content; `null` means the member is absent.
  final List<InlineValue>? segments;

  /// Type-specific and unknown members, preserved verbatim.
  final Map<String, Object?> extension;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PageBlock &&
          other.id == id &&
          other.type == type &&
          other.parentId == parentId &&
          other.parentPresent == parentPresent &&
          jsonDeepEquals(other.props, props) &&
          _segmentsEqual(other.segments, segments) &&
          jsonDeepEquals(other.extension, extension));

  @override
  int get hashCode => Object.hash(id, type, parentId, parentPresent, jsonDeepHash(props), jsonDeepHash(extension), _segmentsHash(segments));

  @override
  String toString() => 'PageBlock(id: $id, type: $type, parentId: $parentId)';
}

bool _segmentsEqual(List<InlineValue>? a, List<InlineValue>? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

int _segmentsHash(List<InlineValue>? segments) {
  if (segments == null) return 0;
  var hash = segments.length;
  for (final segment in segments) {
    hash = 0x1fffffff & (hash * 31 + segment.hashCode);
  }
  return hash;
}
