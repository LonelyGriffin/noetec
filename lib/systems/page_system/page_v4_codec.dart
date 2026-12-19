// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Strict reader and deterministic writer for the page-file-format-v4
// projection (docs/contracts/page-file-format-v4.md). The page root block,
// typed blocks, content, properties, and references use the shared block
// schema in lib/entity/page/schema/ so that a future sync payload can carry
// the same shape.
//
// The canonical writer emits UTF-8 without BOM, LF line endings, one block
// object per physical line, envelope members in the order `format`, `version`,
// `id`, `props`, `blocks` and extension members sorted lexicographically.
// Blocks are always written in document preorder derived from `parent` links
// and sibling order, so repeated serialization of unchanged domain state
// produces identical bytes.

import 'dart:convert';

import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/page/schema/page_document.dart';
import 'package:noetec/service/strict_json.dart';

/// Thrown when a page file violates the v4 contract
/// (docs/contracts/page-file-format-v4.md §6).
class PageV4Exception extends FormatException {
  PageV4Exception(super.message, [super.source, super.offset]);
}

class PageV4Codec {
  PageV4Codec._();

  /// Required envelope `format` member (§2).
  static const String formatName = 'noetec.page';

  /// Required envelope `version` member (§2, §8).
  static const int formatVersion = 4;

  static const List<String> _blockOrder = ['id', 'type', 'parent', 'props', 'segments'];

  /// Serializes [document] to its canonical byte form (§3.2).
  static List<int> encode(PageDocument document) {
    _validateTree(document.blocks, document.pageId);
    final orderedBlocks = _preorderBlocks(document.blocks);

    final buffer = StringBuffer('{\n')
      ..write('  "format": ')
      ..write(writeStrictJsonString(formatName))
      ..write(',\n  "version": ')
      ..write(formatVersion)
      ..write(',\n  "id": ')
      ..write(writeStrictJsonString(document.pageId));

    if (document.props != null) {
      buffer
        ..write(',\n  "props": ')
        ..write(writeStrictJsonString(document.props));
    }

    if (orderedBlocks.isEmpty) {
      buffer.write(',\n  "blocks": []');
    } else {
      buffer.write(',\n  "blocks": [\n');
      for (var i = 0; i < orderedBlocks.length; i++) {
        buffer
          ..write('    ')
          ..write(writeStrictJsonString(_blockToJson(orderedBlocks[i])))
          ..write(i + 1 < orderedBlocks.length ? ',\n' : '\n');
      }
      buffer.write('  ]');
    }

    final extensionKeys = document.extension.keys.toList()..sort(compareStrictJsonKeys);
    for (final key in extensionKeys) {
      buffer
        ..write(',\n  "')
        ..write(escapeStrictJsonString(key))
        ..write('": ')
        ..write(writeStrictJsonString(document.extension[key]));
    }

    buffer.write('\n}\n');
    return utf8.encode(buffer.toString());
  }

  /// Parses and validates a page file (§3.1, §4, §6).
  ///
  /// Rejects duplicate JSON keys and block IDs, invalid UTF-8, unsafe
  /// numbers, missing or malformed required members, missing parents, cycles,
  /// and a block repeating the page root ID. Unknown envelope members, block
  /// types, inline types, and members are retained verbatim. The returned
  /// document carries blocks in document preorder (sibling order follows the
  /// source array), so a decode/encode/decode cycle preserves domain
  /// equality.
  static PageDocument decode(List<int> bytes) {
    final parsed = parseStrictJson(bytes);
    if (parsed is! Map<String, Object?>) {
      throw PageV4Exception('page file must contain a single JSON object');
    }
    final root = parsed;

    if (root['format'] != formatName) {
      throw PageV4Exception('missing or unknown "format" member (expected "$formatName")');
    }
    final version = root['version'];
    if (version is! int || version != formatVersion) {
      throw PageV4Exception('missing or unsupported "version" member (expected integer $formatVersion)');
    }
    final id = root['id'];
    if (id is! String || id.isEmpty) {
      throw PageV4Exception('missing or malformed "id" member');
    }
    Map<String, Object?>? props;
    if (root.containsKey('props')) {
      final propsValue = root['props'];
      if (propsValue is! Map<String, Object?>) {
        throw PageV4Exception('"props" must be an object');
      }
      final title = propsValue['title'];
      if (title != null && title is! String) {
        throw PageV4Exception('"props.title" must be a string or null');
      }
      props = propsValue;
    }
    if (!root.containsKey('blocks')) {
      throw PageV4Exception('missing "blocks" member');
    }
    final blocksValue = root['blocks'];
    if (blocksValue is! List<Object?>) {
      throw PageV4Exception('"blocks" must be an array');
    }

    final extension = <String, Object?>{};
    for (final entry in root.entries) {
      if (!PageDocument.knownEnvelopeMembers.contains(entry.key)) {
        extension[entry.key] = entry.value;
      }
    }

    final blocks = <PageBlock>[for (final raw in blocksValue) _parseBlock(raw)];
    _validateTree(blocks, id);
    return PageDocument(pageId: id, props: props, blocks: _preorderBlocks(blocks), extension: extension);
  }

  static PageBlock _parseBlock(Object? raw) {
    if (raw is! Map<String, Object?>) {
      throw PageV4Exception('every block must be a JSON object');
    }
    final id = raw['id'];
    if (id is! String || id.isEmpty) {
      throw PageV4Exception('block is missing a well-formed "id" member');
    }
    final type = raw['type'];
    if (type is! String || type.isEmpty) {
      throw PageV4Exception('block "$id" is missing a well-formed "type" member');
    }
    String? parentId;
    var parentPresent = false;
    if (raw.containsKey('parent')) {
      parentPresent = true;
      final parent = raw['parent'];
      if (parent != null && parent is! String) {
        throw PageV4Exception('block "$id" has a "parent" member that is not a string or null');
      }
      parentId = parent as String?;
    }
    Map<String, Object?>? props;
    if (raw.containsKey('props')) {
      final propsValue = raw['props'];
      if (propsValue is! Map<String, Object?>) {
        throw PageV4Exception('block "$id" has a "props" member that is not an object');
      }
      props = propsValue;
    }
    List<InlineValue>? segments;
    if (raw.containsKey('segments')) {
      final segmentsValue = raw['segments'];
      if (segmentsValue is! List<Object?>) {
        throw PageV4Exception('block "$id" has a "segments" member that is not an array');
      }
      segments = <InlineValue>[for (final rawSegment in segmentsValue) _parseInlineValue(rawSegment, id)];
    }
    final extension = <String, Object?>{};
    for (final entry in raw.entries) {
      if (!PageBlock.knownMembers.contains(entry.key)) {
        extension[entry.key] = entry.value;
      }
    }
    return PageBlock(id: id, type: type, parentId: parentId, parentPresent: parentPresent, props: props, segments: segments, extension: extension);
  }

  static InlineValue _parseInlineValue(Object? raw, String blockId) {
    if (raw is! Map<String, Object?>) {
      throw PageV4Exception('block "$blockId" has a segment that is not a JSON object');
    }
    final type = raw['type'];
    if (type is! String || type.isEmpty) {
      throw PageV4Exception('block "$blockId" has a segment without a well-formed "type" member');
    }
    final fields = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key != 'type') {
        fields[entry.key] = entry.value;
      }
    }
    if (type == 'blob') {
      // Strict reference validation (content-addressed-blobs-v1 §3):
      // malformed hashes, unsafe sizes, and type-confused known members are
      // rejected rather than guessed; unknown members stay in [fields].
      try {
        BlobReference.fromJson(fields);
      } on ArgumentError catch (e) {
        throw PageV4Exception('block "$blockId" has a malformed blob reference: ${e.message}');
      }
    }
    return InlineValue(type, fields);
  }

  /// Enforces the tree invariants of §4: unique block IDs, every non-null
  /// parent resolvable within the page, and no cycles.
  static void _validateTree(List<PageBlock> blocks, String pageId) {
    final byId = <String, PageBlock>{};
    for (final block in blocks) {
      if (block.id == pageId) {
        throw PageV4Exception('block "${block.id}" repeats the page root ID');
      }
      if (byId.containsKey(block.id)) {
        throw PageV4Exception('duplicate block ID "${block.id}"');
      }
      byId[block.id] = block;
    }
    for (final block in blocks) {
      final parentId = block.parentId;
      if (parentId != null && !byId.containsKey(parentId)) {
        throw PageV4Exception('block "${block.id}" has missing parent "$parentId"');
      }
    }
    for (final block in blocks) {
      final ancestors = <String>{};
      var current = block.parentId;
      while (current != null) {
        if (!ancestors.add(current)) {
          throw PageV4Exception('block "${block.id}" is part of a parent cycle');
        }
        current = byId[current]!.parentId;
      }
    }
  }

  /// Orders blocks in document preorder: roots in their relative input order,
  /// each subtree depth-first, sibling order taken from the input array.
  static List<PageBlock> _preorderBlocks(List<PageBlock> blocks) {
    final childrenByParent = <String?, List<PageBlock>>{};
    for (final block in blocks) {
      (childrenByParent[block.parentId] ??= <PageBlock>[]).add(block);
    }
    final result = <PageBlock>[];
    final stack = <PageBlock>[...(childrenByParent[null] ?? const <PageBlock>[]).reversed];
    while (stack.isNotEmpty) {
      final block = stack.removeLast();
      result.add(block);
      final children = childrenByParent[block.id];
      if (children != null) {
        for (var i = children.length - 1; i >= 0; i--) {
          stack.add(children[i]);
        }
      }
    }
    assert(result.length == blocks.length, 'validateTree must guarantee every block is reachable from the roots');
    return result;
  }

  static OrderedJsonObject _blockToJson(PageBlock block) {
    final members = <String, Object?>{'id': block.id, 'type': block.type};
    if (block.parentPresent) {
      members['parent'] = block.parentId;
    }
    if (block.props != null) {
      members['props'] = block.props;
    }
    if (block.segments != null) {
      members['segments'] = [for (final segment in block.segments!) _inlineToJson(segment)];
    }
    members.addAll(block.extension);
    return OrderedJsonObject.of(members, firstKeys: _blockOrder);
  }

  static OrderedJsonObject _inlineToJson(InlineValue segment) {
    final fieldKeys = segment.fields.keys.toList()..sort(compareStrictJsonKeys);
    return OrderedJsonObject([MapEntry('type', segment.type), for (final key in fieldKeys) MapEntry(key, segment.fields[key])]);
  }
}
