// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/foundation.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/selection.dart';

class PageEntity {
  final String id;
  final Map<String, BlockEntity> blocks = {};
  final List<BlockEntity> rootBlocks = [];
  final ValueNotifier<SelectionEntity> selection = ValueNotifier(const NoSelectionEntity());
  final ValueNotifier<int> structureVersion = ValueNotifier(0);
  bool _disposed = false;

  /// The resolved properties of the page root block (`type=page`). `title`
  /// lives here; the page's identity is its stable block ID.
  final Map<String, Object?> rootProps;

  /// Display title from the root block's `title` property.
  String get title {
    final title = rootProps['title'];
    return title is String && title.isNotEmpty ? title : 'untitled';
  }

  PageEntity({required this.id, Map<String, Object?>? rootProps}) : rootProps = rootProps ?? {};

  BlockEntity? getBlockById(String blockId) => blocks[blockId];

  void notifyStructureChanged() {
    if (_disposed) return;
    structureVersion.value++;
  }

  void removeBlock(String blockId) {
    final block = blocks[blockId];
    if (block == null) return;

    _detach(block);
    void removeFromIndex(BlockEntity node) {
      blocks.remove(node.id);
      for (final child in node.children) {
        removeFromIndex(child);
      }
    }

    removeFromIndex(block);
    block.dispose();
    notifyStructureChanged();
  }

  void _detach(BlockEntity block) {
    if (block.parentId == null) {
      rootBlocks.remove(block);
    } else {
      blocks[block.parentId]?.children.remove(block);
    }
  }

  void addBlock(BlockEntity block, String? afterBlockId) {
    final siblings = _siblingsFor(block);
    _detachExisting(block);
    if (afterBlockId == null) {
      siblings.insert(0, block);
    } else {
      final index = siblings.indexWhere((b) => b.id == afterBlockId);
      if (index != -1) {
        siblings.insert(index + 1, block);
      } else {
        siblings.add(block);
      }
    }
    blocks[block.id] = block;
    notifyStructureChanged();
  }

  void addBlockAt(BlockEntity block, int index) {
    final siblings = _siblingsFor(block);
    _detachExisting(block);
    final clamped = index.clamp(0, siblings.length);
    siblings.insert(clamped, block);
    blocks[block.id] = block;
    notifyStructureChanged();
  }

  void _detachExisting(BlockEntity block) {
    final existing = blocks[block.id];
    if (existing != null) {
      _detach(existing);
    }
  }

  List<BlockEntity> _siblingsFor(BlockEntity block) {
    if (block.parentId == null) return rootBlocks;
    final parentBlock = blocks[block.parentId];
    if (parentBlock == null) {
      throw ArgumentError('Parent block with id ${block.parentId} does not exist');
    }
    return parentBlock.children;
  }

  List<String> flatBlockIds() {
    final result = <String>[];
    void visit(BlockEntity b) {
      result.add(b.id);
      for (final child in b.children) {
        visit(child);
      }
    }

    for (final b in rootBlocks) {
      visit(b);
    }
    return result;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    selection.dispose();
    structureVersion.dispose();
    for (final block in rootBlocks) {
      block.dispose();
    }
  }
}
