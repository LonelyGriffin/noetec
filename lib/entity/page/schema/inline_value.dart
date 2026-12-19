// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/service/json_values.dart';

/// One typed inline value of a block's rich-text `segments` array
/// (docs/contracts/page-file-format-v4.md §5). The inline codec is shared
/// with sync payloads; known and unknown inline types alike keep their type
/// and never degrade to plain text.
///
/// [fields] holds every member except `type` and is preserved verbatim for
/// inline types this version does not interpret.
class InlineValue {
  InlineValue(this.type, [Map<String, Object?>? fields]) : fields = Map.unmodifiable(fields ?? const {}) {
    if (type.isEmpty) {
      throw ArgumentError.value(type, 'type', 'must not be empty');
    }
    if (this.fields.containsKey('type')) {
      throw ArgumentError.value(fields, 'fields', 'must not contain the reserved "type" member');
    }
  }

  /// Plain text inline value.
  factory InlineValue.text(String text, {Map<String, Object?> extra = const {}}) => InlineValue('text', {'text': text, ...extra});

  /// Code inline value; the text is the code content.
  factory InlineValue.code(String code, {Map<String, Object?> extra = const {}}) => InlineValue('code', {'text': code, ...extra});

  /// External link inline value. An absent title stays absent.
  factory InlineValue.link({required String text, required String url, String? title}) => InlineValue('link', {'text': text, 'url': url, if (title != null) 'title': title});

  /// Reference to another page or block by ID. References store IDs and
  /// display current titles; the title is never part of the stored value.
  factory InlineValue.ref(String target) => InlineValue('ref', {'target': target});

  /// Blob-backed media: a typed reference to one content-addressed object
  /// (docs/contracts/content-addressed-blobs-v1.md). Media keeps its `blob`
  /// type and never degrades to plain text; authorship of the reference is
  /// bound by the signed transaction that carries it, not by the hash.
  /// [extra] may add unknown members but MUST NOT redeclare a reference
  /// member (`algorithm`, `hash`, `size`, `mime`, `name`) — silently
  /// overriding the typed fields would let identity be swapped before any
  /// strict reader sees the value.
  factory InlineValue.blob(BlobReference reference, {Map<String, Object?> extra = const {}}) {
    final collision = extra.keys.where(BlobReference.knownMembers.contains).toList();
    if (collision.isNotEmpty) {
      throw ArgumentError.value(extra, 'extra', 'must not redeclare reference members: $collision');
    }
    return InlineValue('blob', {...reference.toJson(), ...extra});
  }

  final String type;
  final Map<String, Object?> fields;

  @override
  bool operator ==(Object other) => identical(this, other) || (other is InlineValue && other.type == type && jsonDeepEquals(other.fields, fields));

  @override
  int get hashCode => Object.hash(type, jsonDeepHash(fields));

  @override
  String toString() => 'InlineValue(type: $type, fields: $fields)';
}
