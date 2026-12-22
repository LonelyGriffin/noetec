// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/user_input_system/handlers/ime_input_handler.dart';

class PointerInputHandler {
  late final PageSystem _pageSystem;
  late final ImeInputHandler _ime;

  void init(PageSystem pageSystem, ImeInputHandler ime) {
    _pageSystem = pageSystem;
    _ime = ime;
  }

  void handleTextClick(String pageId, String blockId, int segmentIndex, int offset) {
    _pageSystem.selection.handleClick(blockId, segmentIndex, offset, pageId: pageId);
    _ime.syncImeState(pageId);
  }

  void handleShiftClick(String pageId, String blockId, int segmentIndex, int offset) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    final anchor = _textAnchor(page.selection.value);
    if (anchor == null) return;

    _pageSystem.selection.setRangeSelection(
      anchorBlockId: anchor.blockId,
      anchorSegmentIndex: anchor.segmentIndex,
      anchorOffset: anchor.offset,
      extentBlockId: blockId,
      extentSegmentIndex: segmentIndex,
      extentOffset: offset,
      pageId: pageId,
    );

    _ime.syncImeState(pageId);
  }

  void handleDragStart(String pageId, String blockId, int segmentIndex, int offset) {
    _pageSystem.selection.handleClick(blockId, segmentIndex, offset, pageId: pageId);
  }

  void handleDragUpdate(String pageId, String blockId, int segmentIndex, int offset) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    final anchor = _textAnchor(page.selection.value);
    if (anchor == null) return;

    _pageSystem.selection.setRangeSelection(
      anchorBlockId: anchor.blockId,
      anchorSegmentIndex: anchor.segmentIndex,
      anchorOffset: anchor.offset,
      extentBlockId: blockId,
      extentSegmentIndex: segmentIndex,
      extentOffset: offset,
      pageId: pageId,
    );
  }

  void handleDragEnd(String pageId) {
    _ime.syncImeState(pageId);
  }

  CursorPositionInTextBlock? _textAnchor(SelectionEntity state) {
    if (state is SingleCursorSelectionEntity) {
      final cursor = state.cursorPos;
      return cursor is CursorPositionInTextBlock ? cursor : null;
    }
    if (state is RangeSelectionEntity) {
      final anchor = state.anchor;
      return anchor is CursorPositionInTextBlock ? anchor : null;
    }
    return null;
  }
}
