// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/systems/page_system/page_system.dart';

class ImeInputHandler {
  late final PageSystem _pageSystem;

  final Map<String, ValueNotifier<TextEditingValue>> _imeStates = {};

  VoidCallback? onPlatformImeUpdateNeeded;

  /// True while a DeltaTextInputClient text-input connection is attached, so
  /// the hardware keyboard handler leaves character insertion to IME deltas.
  bool deltaClientAttached = false;

  void init(PageSystem pageSystem) {
    _pageSystem = pageSystem;
  }

  ValueNotifier<TextEditingValue> getImeState(String pageId) {
    return _imeStates.putIfAbsent(pageId, () => ValueNotifier(TextEditingValue.empty));
  }

  void clearPage(String pageId) {
    _imeStates.remove(pageId)?.dispose();
  }

  void dispose() {
    for (final state in _imeStates.values) {
      state.dispose();
    }
    _imeStates.clear();
    onPlatformImeUpdateNeeded = null;
  }

  void syncImeState(String pageId) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    getImeState(pageId).value = _computeTextEditingValue(page);
    onPlatformImeUpdateNeeded?.call();
  }

  void handleTextDeltas(String pageId, List<TextEditingDelta> deltas) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    for (final delta in deltas) {
      switch (delta) {
        case TextEditingDeltaInsertion():
          _handleInsertion(page, pageId, delta);
        case TextEditingDeltaReplacement():
          _handleReplacement(page, pageId, delta);
        case TextEditingDeltaNonTextUpdate():
          _handleNonTextUpdate(page, pageId, delta);
        default:
          break;
      }
    }
  }

  void _handleInsertion(PageEntity page, String pageId, TextEditingDeltaInsertion delta) {
    final target = _globalToLocal(page, delta.insertionOffset);
    if (target == null) {
      _refreshCache(page, pageId);
      return;
    }

    if (page.selection.value is RangeSelectionEntity) {
      _pageSystem.editing.deleteSelection(pageId: pageId);
    }

    _pageSystem.editing.insertText(target.flatOffset, delta.textInserted, pageId: pageId, blockId: target.blockId);
    _refreshCache(page, pageId);
  }

  void _handleReplacement(PageEntity page, String pageId, TextEditingDeltaReplacement delta) {
    final start = _globalToLocal(page, delta.replacedRange.start);
    final end = _globalToLocal(page, delta.replacedRange.end);
    if (start == null || end == null) {
      _refreshCache(page, pageId);
      return;
    }

    if (start.blockId == end.blockId) {
      _pageSystem.editing.replaceText(start.flatOffset, end.flatOffset, delta.replacementText, pageId: pageId, blockId: start.blockId);
    } else {
      final anchor = _localToCursor(page, start);
      final extent = _localToCursor(page, end);
      if (anchor == null || extent == null) {
        _refreshCache(page, pageId);
        return;
      }
      _pageSystem.editing.deleteSelection(
        pageId: pageId,
        selection: RangeSelectionEntity(anchor: anchor, extent: extent),
      );
      _pageSystem.editing.insertText(start.flatOffset, delta.replacementText, pageId: pageId);
    }

    _refreshCache(page, pageId);
  }

  void _handleNonTextUpdate(PageEntity page, String pageId, TextEditingDeltaNonTextUpdate delta) {
    final base = _globalToLocal(page, delta.selection.baseOffset);
    final extent = _globalToLocal(page, delta.selection.extentOffset);
    if (base == null || extent == null) {
      _refreshCache(page, pageId);
      return;
    }

    if (delta.selection.isCollapsed || (base.blockId == extent.blockId && base.flatOffset == extent.flatOffset)) {
      _pageSystem.selection.setCursorPosition(base.flatOffset, pageId: pageId, blockId: base.blockId);
    } else {
      final anchor = _localToCursor(page, base);
      final extentCursor = _localToCursor(page, extent);
      if (anchor == null || extentCursor == null) {
        _refreshCache(page, pageId);
        return;
      }
      page.selection.value = RangeSelectionEntity(anchor: anchor, extent: extentCursor);
    }

    _refreshCache(page, pageId);
  }

  void _refreshCache(PageEntity page, String pageId) {
    getImeState(pageId).value = _computeTextEditingValue(page);
  }

  CursorPositionInTextBlock? _localToCursor(PageEntity page, ({String blockId, int flatOffset}) local) {
    final block = page.getBlockById(local.blockId);
    if (block is! TextBlockEntity) return null;
    return block.cursorPosFromFlatOffset(local.flatOffset);
  }

  /// Maps an offset in the page-wide IME string (text blocks joined by '\n')
  /// to the containing block and its local flat offset. Offsets outside
  /// `0..text.length` are rejected rather than clamped.
  ({String blockId, int flatOffset})? _globalToLocal(PageEntity page, int globalOffset) {
    if (globalOffset < 0) return null;
    var cursor = 0;

    for (final blockId in page.flatBlockIds()) {
      final block = page.getBlockById(blockId);
      if (block is! TextBlockEntity) continue;
      final length = block.computeAllSegmentsText().length;
      final end = cursor + length;
      if (globalOffset <= end) {
        return (blockId: block.id, flatOffset: globalOffset - cursor);
      }
      cursor = end + 1;
    }

    return null;
  }

  TextEditingValue _computeTextEditingValue(PageEntity page) {
    final buffer = StringBuffer();
    final blockOffsets = <String, int>{};
    final textBlocks = <TextBlockEntity>[];
    for (final id in page.flatBlockIds()) {
      final block = page.getBlockById(id);
      if (block is TextBlockEntity) textBlocks.add(block);
    }

    for (var i = 0; i < textBlocks.length; i++) {
      final block = textBlocks[i];
      blockOffsets[block.id] = buffer.length;
      buffer.write(block.computeAllSegmentsText());
      if (i < textBlocks.length - 1) {
        buffer.write('\n');
      }
    }

    final fullText = buffer.toString();
    final selection = page.selection.value;

    if (selection is SingleCursorSelectionEntity) {
      final cursor = selection.cursorPos;
      if (cursor is CursorPositionInTextBlock) {
        final block = page.getBlockById(cursor.blockId);
        if (block is TextBlockEntity) {
          final blockStart = blockOffsets[cursor.blockId] ?? 0;
          final flatInBlock = block.flatOffsetFromCursor(cursor.segmentIndex, cursor.offset);
          final globalOffset = blockStart + flatInBlock;
          return TextEditingValue(
            text: fullText,
            selection: TextSelection.collapsed(offset: globalOffset),
          );
        }
      }
    }

    if (selection is RangeSelectionEntity) {
      final anchor = selection.anchor;
      final extent = selection.extent;
      if (anchor is CursorPositionInTextBlock && extent is CursorPositionInTextBlock) {
        final anchorBlock = page.getBlockById(anchor.blockId);
        final extentBlock = page.getBlockById(extent.blockId);
        if (anchorBlock is TextBlockEntity && extentBlock is TextBlockEntity) {
          final anchorStart = blockOffsets[anchor.blockId] ?? 0;
          final extentStart = blockOffsets[extent.blockId] ?? 0;
          final anchorFlat = anchorStart + anchorBlock.flatOffsetFromCursor(anchor.segmentIndex, anchor.offset);
          final extentFlat = extentStart + extentBlock.flatOffsetFromCursor(extent.segmentIndex, extent.offset);
          return TextEditingValue(
            text: fullText,
            selection: TextSelection(baseOffset: anchorFlat, extentOffset: extentFlat),
          );
        }
      }
    }

    return TextEditingValue(text: fullText);
  }
}
