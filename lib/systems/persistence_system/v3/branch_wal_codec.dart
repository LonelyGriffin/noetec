// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Deterministic serialization of unsaved-branch WAL entries for the v3 writer
// state (STORAGE_REDESIGN_PLAN.md §11: "WAL несохранённых веток с исходными
// версиями базы"). Every payload is canonical JSON (sorted keys, strict number
// model), so equal branch state always yields equal stored bytes regardless of
// map iteration order or session history; deletedProps, staged deletes, base
// field versions, and every created ID round-trip exactly.

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';

class BranchWalCodecException implements Exception {
  BranchWalCodecException(this.message);

  final String message;

  @override
  String toString() => 'BranchWalCodecException: $message';
}

final class BranchWalCodec {
  const BranchWalCodec();

  List<String> encodeCreatedBlockIds(List<String> createdBlockIds) {
    final sorted = createdBlockIds.toList()..sort();
    return [for (final id in sorted) _requireId(id, 'created block ID')];
  }

  List<int> encodeBaseBlock(BlockSaveBase base) {
    return canonicalJson.encode({
      'block': _requireId(base.blockId, 'block ID'),
      'type': base.type,
      if (base.content != null) 'content': base.content,
      'props': base.props,
      if (base.parentId != null) 'parent': _requireId(base.parentId!, 'parent ID'),
      'order': base.orderKey,
      'fieldBase': {
        for (final entry in base.fieldBaseVersions.entries) entry.key: [for (final version in entry.value) version.canonical],
      },
    });
  }

  BlockSaveBase decodeBaseBlock(List<int> bytes) {
    final Object? parsed;
    try {
      parsed = canonicalJson.decode(bytes);
    } on Object catch (e) {
      throw BranchWalCodecException('invalid base-block payload: $e');
    }
    if (parsed is! Map<String, Object?>) {
      throw BranchWalCodecException('base-block payload must be a JSON object');
    }
    final blockId = _requireId(parsed['block'], 'block ID');
    final type = parsed['type'];
    if (type is! String || type.isEmpty) {
      throw BranchWalCodecException('base-block payload has a malformed "type" member');
    }
    final order = parsed['order'];
    if (order is! String || order.isEmpty) {
      throw BranchWalCodecException('base-block payload has a malformed "order" member');
    }
    final props = parsed['props'];
    if (props is! Map<String, Object?>) {
      throw BranchWalCodecException('base-block payload has a malformed "props" member');
    }
    final fieldBase = parsed['fieldBase'];
    if (fieldBase is! Map<String, Object?>) {
      throw BranchWalCodecException('base-block payload has a malformed "fieldBase" member');
    }
    final fieldBaseVersions = <String, List<ValueVersionId>>{};
    for (final entry in fieldBase.entries) {
      final versions = entry.value;
      if (versions is! List<Object?>) {
        throw BranchWalCodecException('base-block payload has a malformed "fieldBase" member');
      }
      fieldBaseVersions[entry.key] = [
        for (final raw in versions)
          () {
            try {
              return ValueVersionId.parse(_requireString(raw, 'fieldBase version'));
            } on SyncIdentityException catch (e) {
              throw BranchWalCodecException('malformed fieldBase version: ${e.message}');
            }
          }(),
      ];
    }
    final parent = parsed['parent'];
    return BlockSaveBase(
      blockId: blockId,
      type: type,
      content: parsed['content'],
      props: props,
      parentId: parent == null ? null : _requireId(parent, 'parent ID'),
      orderKey: order,
      fieldBaseVersions: fieldBaseVersions,
    );
  }

  List<int> encodeCurrentBlock(BlockSaveState state) {
    final deletedProps = state.deletedProps.toList()..sort();
    return canonicalJson.encode({
      'block': _requireId(state.blockId, 'block ID'),
      'type': state.type,
      if (state.content != null) 'content': state.content,
      'props': state.props,
      'deletedProps': deletedProps,
      if (state.parentId != null) 'parent': _requireId(state.parentId!, 'parent ID'),
      'order': state.orderKey,
    });
  }

  BlockSaveState decodeCurrentBlock(List<int> bytes) {
    final Object? parsed;
    try {
      parsed = canonicalJson.decode(bytes);
    } on Object catch (e) {
      throw BranchWalCodecException('invalid current-block payload: $e');
    }
    if (parsed is! Map<String, Object?>) {
      throw BranchWalCodecException('current-block payload must be a JSON object');
    }
    final blockId = _requireId(parsed['block'], 'block ID');
    final type = parsed['type'];
    if (type is! String || type.isEmpty) {
      throw BranchWalCodecException('current-block payload has a malformed "type" member');
    }
    final props = parsed['props'];
    if (props is! Map<String, Object?>) {
      throw BranchWalCodecException('current-block payload has a malformed "props" member');
    }
    final deletedProps = parsed['deletedProps'];
    if (deletedProps is! List<Object?>) {
      throw BranchWalCodecException('current-block payload has a malformed "deletedProps" member');
    }
    final order = parsed['order'];
    if (order is! String || order.isEmpty) {
      throw BranchWalCodecException('current-block payload has a malformed "order" member');
    }
    final parent = parsed['parent'];
    return BlockSaveState(
      blockId: blockId,
      type: type,
      content: parsed['content'],
      props: props,
      deletedProps: {for (final raw in deletedProps) _requireString(raw, 'deletedProp')},
      parentId: parent == null ? null : _requireId(parent, 'parent ID'),
      orderKey: order,
    );
  }

  List<int> encodeDelete(DeleteIntent delete) {
    return canonicalJson.encode({
      'block': _requireId(delete.blockId, 'block ID'),
      'base': [
        for (final version in [...delete.base]..sort()) version.canonical,
      ],
    });
  }

  DeleteIntent decodeDelete(List<int> bytes) {
    final Object? parsed;
    try {
      parsed = canonicalJson.decode(bytes);
    } on Object catch (e) {
      throw BranchWalCodecException('invalid delete payload: $e');
    }
    if (parsed is! Map<String, Object?>) {
      throw BranchWalCodecException('delete payload must be a JSON object');
    }
    final base = parsed['base'];
    if (base is! List<Object?>) {
      throw BranchWalCodecException('delete payload has a malformed "base" member');
    }
    return DeleteIntent(
      blockId: _requireId(parsed['block'], 'block ID'),
      base: [
        for (final raw in base)
          () {
            try {
              return ValueVersionId.parse(_requireString(raw, 'delete base version'));
            } on SyncIdentityException catch (e) {
              throw BranchWalCodecException('malformed delete base version: ${e.message}');
            }
          }(),
      ],
    );
  }

  static String _requireString(Object? raw, String what) {
    if (raw is! String || raw.isEmpty) {
      throw BranchWalCodecException('malformed $what');
    }
    return raw;
  }

  static String _requireId(Object? raw, String what) => _requireString(raw, what);
}
