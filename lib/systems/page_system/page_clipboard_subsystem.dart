// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Plain-text clipboard over the page model (STORAGE_REDESIGN_PLAN.md этап 7):
// the Markdown clipboard pipeline is gone with the Markdown storage. Copy
// serializes the selected blocks as plain text (blocks separated by blank
// lines); paste splits text into blocks on blank lines. Block IDs for pasted
// blocks are generated ONCE here at dispatch time — the persistence layer
// snapshots the resulting editor state into the durable branch WAL, so a
// replayed session reproduces these identities; nothing generates IDs during
// replay.

import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/page_edit_action.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/page_system/segment_utils.dart';

class PageClipboardSubsystem {
  final PageSystem _pageSystem;
  final IIdService _idService;

  PageClipboardSubsystem(this._pageSystem, this._idService);

  String? extractSelectionText({String? pageId}) {
    final page = pageId != null ? _pageSystem.openPages[pageId] : _pageSystem.getActivePage();
    if (page == null) return null;
    return _extractSelectedText(page);
  }

  void paste(String text, {String? pageId, SelectionEntity? selection}) {
    final page = pageId != null ? _pageSystem.openPages[pageId] : _pageSystem.getActivePage();
    if (page == null) return;

    final target = selection ?? page.selection.value;
    if (target is RangeSelectionEntity) {
      _pageSystem.editing.deleteSelection(pageId: page.id, selection: target);
    }

    final current = page.selection.value;
    if (current is! SingleCursorSelectionEntity) return;

    final cursor = current.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final flatOffset = cursor.flatOffsetIn(page);
    final lines = text.replaceAll('\r\n', '\n').split(RegExp(r'\n\s*\n')).map((chunk) => chunk.trim()).where((chunk) => chunk.isNotEmpty).toList();

    if (lines.isEmpty) return;

    if (lines.length == 1) {
      _insertSegmentsAtCursor(page, cursor, [TextSegment(text: lines.first)]);
    } else {
      _insertBlocksAtCursor(page, cursor, lines);
    }

    // Record the paste so the durable branch WAL snapshots it (state-based:
    // the created block IDs were assigned above, at dispatch time).
    _pageSystem.actionDispatcher.dispatch(page.id, PasteTextAction(blockId: cursor.blockId, clipboardContent: text, flatOffset: flatOffset));
  }

  String? _extractSelectedText(PageEntity page) {
    final selection = page.selection.value;
    if (selection is! RangeSelectionEntity) return null;

    final anchor = selection.anchor;
    final extent = selection.extent;
    if (anchor is! CursorPositionInTextBlock || extent is! CursorPositionInTextBlock) {
      return null;
    }

    final (first, last) = orderedCursors(page, anchor, extent);
    if (first == null || last == null) return null;

    if (first.blockId == last.blockId) {
      final block = page.getBlockById(first.blockId);
      if (block is! TextBlockEntity) return null;

      final firstFlat = block.flatOffsetFromCursor(first.segmentIndex, first.offset);
      final lastFlat = block.flatOffsetFromCursor(last.segmentIndex, last.offset);

      return block.computeAllSegmentsText().substring(firstFlat, lastFlat);
    }

    final ids = page.flatBlockIds();
    final firstIdx = ids.indexOf(first.blockId);
    final lastIdx = ids.indexOf(last.blockId);

    final parts = <String>[];

    for (var i = firstIdx; i <= lastIdx; i++) {
      final block = page.getBlockById(ids[i]);
      if (block is! TextBlockEntity) continue;

      if (i == firstIdx) {
        final firstFlat = block.flatOffsetFromCursor(first.segmentIndex, first.offset);
        parts.add(block.computeAllSegmentsText().substring(firstFlat));
      } else if (i == lastIdx) {
        final lastFlat = block.flatOffsetFromCursor(last.segmentIndex, last.offset);
        parts.add(block.computeAllSegmentsText().substring(0, lastFlat));
      } else {
        parts.add(block.computeAllSegmentsText());
      }
    }

    return parts.join('\n\n');
  }

  void _insertSegmentsAtCursor(PageEntity page, CursorPositionInTextBlock cursor, List<TextSegment> pasteSegments) {
    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final flatOffset = block.flatOffsetFromCursor(cursor.segmentIndex, cursor.offset);
    final segs = List.of(block.segments);

    final (before, after) = splitSegmentsAt(segs, flatOffset);

    final newSegs = [...before, ...pasteSegments, ...after];
    final normalized = normalizeSegments(newSegs);

    block.segments.replaceRange(0, block.segments.length, normalized);
    block.hasContent = true;

    final pastedLength = pasteSegments.fold<int>(0, (sum, s) => sum + s.text.length);
    final newCursorFlat = flatOffset + pastedLength;

    page.selection.value = SingleCursorSelectionEntity(cursorPos: block.cursorPosFromFlatOffset(newCursorFlat));
  }

  void _insertBlocksAtCursor(PageEntity page, CursorPositionInTextBlock cursor, List<String> lines) {
    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final flatOffset = block.flatOffsetFromCursor(cursor.segmentIndex, cursor.offset);
    final segs = List.of(block.segments);

    final (before, after) = splitSegmentsAt(segs, flatOffset);

    final currentBlockNewSegs = [...before, TextSegment(text: lines.first)];
    final currentNormalized = normalizeSegments(currentBlockNewSegs);
    block.segments.replaceRange(0, block.segments.length, currentNormalized);
    block.hasContent = true;

    final siblings = block.parentId == null ? page.rootBlocks : (page.getBlockById(block.parentId!)?.children ?? page.rootBlocks);
    var insertIdx = siblings.indexOf(block) + 1;

    for (var i = 1; i < lines.length - 1; i++) {
      final middleBlock = TextBlockEntity(
        id: _idService.generateId(),
        parentId: block.parentId,
        segments: [TextSegment(text: lines[i])],
      );
      page.addBlockAt(middleBlock, insertIdx);
      insertIdx++;
    }

    final afterBlockSegs = [TextSegment(text: lines.last), ...after];
    final afterNormalized = normalizeSegments(afterBlockSegs);

    final newBlock = TextBlockEntity(id: _idService.generateId(), parentId: block.parentId, segments: afterNormalized);
    page.addBlockAt(newBlock, insertIdx);

    page.selection.value = SingleCursorSelectionEntity(cursorPos: newBlock.cursorPosFromFlatOffset(lines.last.length));
  }
}

extension on CursorPositionInTextBlock {
  int flatOffsetIn(PageEntity page) {
    final block = page.getBlockById(blockId);
    if (block is! TextBlockEntity) return 0;
    return block.flatOffsetFromCursor(segmentIndex, offset);
  }
}
