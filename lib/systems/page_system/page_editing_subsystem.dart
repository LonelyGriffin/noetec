// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/page_edit_action.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/page_system/page_action_dispatcher.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/page_system/segment_utils.dart';

class PageEditingSubsystem {
  final PageSystem _pageSystem;
  final IIdService _idService;
  final PageActionDispatcher _dispatcher;

  PageEditingSubsystem(this._pageSystem, this._idService, this._dispatcher);

  void applyAction(String pageId, PageEditAction action) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    final block = page.getBlockById(action.blockId);
    if (block is! TextBlockEntity) return;

    switch (action) {
      case InsertTextAction(:final flatOffset, :final text):
        _applyInsertText(block, flatOffset, text);
      case DeleteTextBackAction(:final flatOffset):
        _applyDeleteBack(page, block, flatOffset);
      case DeleteTextForwardAction(:final flatOffset):
        _applyDeleteForward(page, block, flatOffset);
      case BlockSplitAction(:final splitOffset, :final newBlockId):
        _applySplit(page, block, splitOffset, newBlockId: newBlockId);
      case ReplaceTextAction(:final flatStart, :final flatEnd, :final replacement):
        _applyReplace(block, flatStart, flatEnd, replacement);
      case PasteTextAction(:final flatOffset, :final clipboardContent):
        _applyInsertText(block, flatOffset, clipboardContent);
      case DeleteSelectionAction(:final anchor, :final extent):
        if (anchor != null && extent != null) {
          final (first, last) = orderedCursors(page, anchor, extent);
          if (first != null && last != null) {
            if (first.blockId == last.blockId) {
              _deleteSelectionSingleBlock(page, first, last);
            } else {
              _deleteSelectionMultiBlock(page, first, last);
            }
          }
        } else {
          final selection = page.selection.value;
          if (selection is RangeSelectionEntity) {
            _deleteSelectionRange(page, selection);
          }
        }
    }
  }

  PageEntity? _resolvePage(String? pageId) => pageId != null ? _pageSystem.openPages[pageId] : _pageSystem.getActivePage();

  void insertText(int flatOffset, String text, {String? pageId, String? blockId}) {
    final page = _resolvePage(pageId);
    if (page == null) return;

    final TextBlockEntity block;
    if (blockId != null) {
      final target = page.getBlockById(blockId);
      if (target is! TextBlockEntity) return;
      block = target;
    } else {
      final selection = page.selection.value;
      if (selection is! SingleCursorSelectionEntity) return;
      final cursor = selection.cursorPos;
      if (cursor is! CursorPositionInTextBlock) return;
      final target = page.getBlockById(cursor.blockId);
      if (target is! TextBlockEntity) return;
      block = target;
    }

    _applyInsertText(block, flatOffset, text);

    final newFlatOffset = flatOffset + text.length;
    final newCursorPos = block.cursorPosFromFlatOffset(newFlatOffset);

    page.selection.value = SingleCursorSelectionEntity(cursorPos: newCursorPos);

    _dispatcher.dispatch(page.id, InsertTextAction(blockId: block.id, flatOffset: flatOffset, text: text));
  }

  void deleteTextBack(int flatOffset, {String? pageId}) {
    final page = _resolvePage(pageId);
    if (page == null) return;

    final selection = page.selection.value;
    if (selection is! SingleCursorSelectionEntity) return;

    final cursor = selection.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    if (flatOffset <= 0) {
      _mergeWithPreviousBlock(page, block);
      // The merge is part of the operation: record it so recovery can replay
      // the complete result instead of silently losing the block join.
      _dispatcher.dispatch(page.id, DeleteTextBackAction(blockId: cursor.blockId, flatOffset: flatOffset));
      return;
    }

    _applyDeleteBack(page, block, flatOffset);

    final newFlatOffset = flatOffset - 1;
    final newCursorPos = block.cursorPosFromFlatOffset(newFlatOffset);

    page.selection.value = SingleCursorSelectionEntity(cursorPos: newCursorPos);

    _dispatcher.dispatch(page.id, DeleteTextBackAction(blockId: cursor.blockId, flatOffset: flatOffset));
  }

  void deleteTextForward(int flatOffset, {String? pageId}) {
    final page = _resolvePage(pageId);
    if (page == null) return;

    final selection = page.selection.value;
    if (selection is! SingleCursorSelectionEntity) return;

    final cursor = selection.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final totalLength = block.computeAllSegmentsText().length;
    if (flatOffset >= totalLength) {
      _mergeWithNextBlock(page, block);
      // Record the merge so recovery replays the complete operation.
      _dispatcher.dispatch(page.id, DeleteTextForwardAction(blockId: cursor.blockId, flatOffset: flatOffset));
      return;
    }

    _applyDeleteForward(page, block, flatOffset);

    final newCursorPos = block.cursorPosFromFlatOffset(flatOffset);

    page.selection.value = SingleCursorSelectionEntity(cursorPos: newCursorPos);

    _dispatcher.dispatch(page.id, DeleteTextForwardAction(blockId: cursor.blockId, flatOffset: flatOffset));
  }

  void splitBlock(int splitOffset, {String? pageId}) {
    final page = _resolvePage(pageId);
    if (page == null) return;

    final selection = page.selection.value;
    if (selection is! SingleCursorSelectionEntity) return;

    final cursor = selection.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final newBlockId = _idService.generateId();
    final newBlock = _applySplit(page, block, splitOffset, newBlockId: newBlockId);

    page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: newBlock.id, segmentIndex: 0, offset: 0));

    _dispatcher.dispatch(page.id, BlockSplitAction(blockId: cursor.blockId, splitOffset: splitOffset, newBlockId: newBlockId));
  }

  void replaceText(int flatStart, int flatEnd, String replacement, {String? pageId, String? blockId}) {
    final page = _resolvePage(pageId);
    if (page == null) return;

    final TextBlockEntity block;
    if (blockId != null) {
      final target = page.getBlockById(blockId);
      if (target is! TextBlockEntity) return;
      block = target;
    } else {
      final selection = page.selection.value;
      if (selection is! SingleCursorSelectionEntity) return;
      final cursor = selection.cursorPos;
      if (cursor is! CursorPositionInTextBlock) return;
      final target = page.getBlockById(cursor.blockId);
      if (target is! TextBlockEntity) return;
      block = target;
    }

    _applyReplace(block, flatStart, flatEnd, replacement);

    final newFlatOffset = flatStart + replacement.length;
    page.selection.value = SingleCursorSelectionEntity(cursorPos: block.cursorPosFromFlatOffset(newFlatOffset));

    _dispatcher.dispatch(page.id, ReplaceTextAction(blockId: block.id, flatStart: flatStart, flatEnd: flatEnd, replacement: replacement));
  }

  void deleteSelection({String? pageId, RangeSelectionEntity? selection}) {
    final page = _resolvePage(pageId);
    if (page == null) return;

    final target = selection ?? page.selection.value;
    if (target is! RangeSelectionEntity) return;

    final range = _deleteSelectionRange(page, target);
    if (range == null) return;

    // Capture the deleted range in the action: after a reload there is no UI
    // selection, so replay must not depend on it.
    _dispatcher.dispatch(page.id, DeleteSelectionAction(blockId: range.first.blockId, anchor: range.first, extent: range.last));
  }

  ({CursorPositionInTextBlock first, CursorPositionInTextBlock last})? _deleteSelectionRange(PageEntity page, RangeSelectionEntity selection) {
    final anchor = selection.anchor;
    final extent = selection.extent;
    if (anchor is! CursorPositionInTextBlock || extent is! CursorPositionInTextBlock) {
      return null;
    }

    final (first, last) = orderedCursors(page, anchor, extent);
    if (first == null || last == null) return null;

    if (first.blockId == last.blockId) {
      _deleteSelectionSingleBlock(page, first, last);
    } else {
      _deleteSelectionMultiBlock(page, first, last);
    }
    return (first: first, last: last);
  }

  void _applyInsertText(TextBlockEntity block, int flatOffset, String text) {
    final insertionPos = block.cursorPosFromFlatOffset(flatOffset);
    final segment = block.segments[insertionPos.segmentIndex];
    final newText = segment.text.replaceRange(insertionPos.offset, insertionPos.offset, text);
    final newSegment = segment.cloneWithText(newText);

    final newSegments = List<TextSegment>.from(block.segments);
    newSegments[insertionPos.segmentIndex] = newSegment;
    block.segments.replaceRange(0, block.segments.length, newSegments);
    block.hasContent = true;
  }

  void _applyDeleteBack(PageEntity page, TextBlockEntity block, int flatOffset) {
    if (flatOffset <= 0) {
      _mergeWithPreviousBlock(page, block);
      return;
    }

    final deletePos = block.charPosFromFlatOffset(flatOffset - 1);
    if (deletePos == null) return;

    final segment = block.segments[deletePos.segmentIndex];
    final newText = segment.text.replaceRange(deletePos.offset, deletePos.offset + 1, '');
    final newSegment = segment.cloneWithText(newText);

    final newSegments = List<TextSegment>.from(block.segments);
    newSegments[deletePos.segmentIndex] = newSegment;
    block.segments.replaceRange(0, block.segments.length, newSegments);
  }

  void _applyDeleteForward(PageEntity page, TextBlockEntity block, int flatOffset) {
    final totalLength = block.computeAllSegmentsText().length;
    if (flatOffset >= totalLength) {
      _mergeWithNextBlock(page, block);
      return;
    }

    final deletePos = block.charPosFromFlatOffset(flatOffset);
    if (deletePos == null) return;

    final segment = block.segments[deletePos.segmentIndex];
    final newText = segment.text.replaceRange(deletePos.offset, deletePos.offset + 1, '');
    final newSegment = segment.cloneWithText(newText);

    final newSegments = List<TextSegment>.from(block.segments);
    newSegments[deletePos.segmentIndex] = newSegment;
    block.segments.replaceRange(0, block.segments.length, newSegments);
  }

  TextBlockEntity _applySplit(PageEntity page, TextBlockEntity block, int splitOffset, {String? newBlockId}) {
    final (beforeSegments, afterSegments) = splitSegmentsAt(List.of(block.segments), splitOffset);

    final normalizedBefore = beforeSegments.isEmpty ? [const TextSegment(text: '')] : beforeSegments;
    final normalizedAfter = afterSegments.isEmpty ? [const TextSegment(text: '')] : afterSegments;

    block.segments.replaceRange(0, block.segments.length, normalizedBefore);
    block.hasContent = true;

    // The block ID is supplied by the caller for live edits (generated once at
    // dispatch time and recorded in BlockSplitAction.newBlockId) so replay
    // reproduces the original identity; only a legacy/call-site-constructed
    // split without an action generates one here.
    final newBlock = TextBlockEntity(id: newBlockId ?? _idService.generateId(), parentId: block.parentId, segments: normalizedAfter, wireType: block.wireType);

    final siblings = block.parentId == null ? page.rootBlocks : (page.getBlockById(block.parentId!)?.children ?? page.rootBlocks);
    final currentIndex = siblings.indexOf(block);
    page.addBlockAt(newBlock, currentIndex + 1);

    return newBlock;
  }

  void _applyReplace(TextBlockEntity block, int flatStart, int flatEnd, String replacement) {
    final segs = List.of(block.segments);

    final (before, fromStart) = splitSegmentsAt(segs, flatStart);
    final rangeLen = flatEnd - flatStart;
    final (replaced, after) = splitSegmentsAt(fromStart, rangeLen);

    final newSegs = <TextSegment>[
      ...before,
      if (replacement.isNotEmpty) replaced.isNotEmpty ? replaced.first.cloneWithText(replacement) : TextSegment(text: replacement),
      ...after,
    ];

    final normalized = normalizeSegments(newSegs);
    block.segments.replaceRange(0, block.segments.length, normalized);
    block.hasContent = true;
  }

  void _mergeWithPreviousBlock(PageEntity page, TextBlockEntity block) {
    final siblings = _siblingsOf(page, block);
    final idx = siblings.indexOf(block);
    if (idx <= 0) return;

    final prevBlock = siblings[idx - 1];
    if (prevBlock is! TextBlockEntity) return;

    _mergeBlocks(page, prevBlock, block);
  }

  void _mergeWithNextBlock(PageEntity page, TextBlockEntity block) {
    final siblings = _siblingsOf(page, block);
    final idx = siblings.indexOf(block);
    if (idx == -1 || idx >= siblings.length - 1) return;

    final nextBlock = siblings[idx + 1];
    if (nextBlock is! TextBlockEntity) return;

    _mergeBlocks(page, block, nextBlock);
  }

  static List<BlockEntity> _siblingsOf(PageEntity page, TextBlockEntity block) {
    if (block.parentId == null) return page.rootBlocks;
    return page.getBlockById(block.parentId!)?.children ?? const <BlockEntity>[];
  }

  void _mergeBlocks(PageEntity page, TextBlockEntity leftBlock, TextBlockEntity rightBlock) {
    // Container merging does not implicitly merge child paragraphs, and
    // retiring a block with properties requires an explicit resolution
    // (02-page-editing-and-saving.spec §Block operations).
    if (leftBlock.parentId != rightBlock.parentId || leftBlock.wireType != rightBlock.wireType || leftBlock.children.isNotEmpty || rightBlock.children.isNotEmpty) {
      return;
    }
    final leftText = leftBlock.computeAllSegmentsText();
    final leftEmpty = leftText.isEmpty;
    final rightEmpty = rightBlock.computeAllSegmentsText().isEmpty;

    if (leftEmpty) {
      if (leftBlock.props?.isNotEmpty ?? false) return;
      page.removeBlock(leftBlock.id);
      page.selection.value = SingleCursorSelectionEntity(cursorPos: rightBlock.cursorPosFromFlatOffset(0));
      return;
    }

    if (rightEmpty) {
      if (rightBlock.props?.isNotEmpty ?? false) return;
      page.removeBlock(rightBlock.id);
      page.selection.value = SingleCursorSelectionEntity(cursorPos: leftBlock.cursorPosFromFlatOffset(leftText.length));
      return;
    }

    if (rightBlock.props?.isNotEmpty ?? false) return;
    final joinOffset = leftText.length;
    final mergedSegments = [...leftBlock.segments, ...rightBlock.segments];

    leftBlock.segments.replaceRange(0, leftBlock.segments.length, mergedSegments);
    leftBlock.hasContent = true;
    page.removeBlock(rightBlock.id);

    page.selection.value = SingleCursorSelectionEntity(cursorPos: leftBlock.cursorPosFromFlatOffset(joinOffset));
  }

  void _deleteSelectionSingleBlock(PageEntity page, CursorPositionInTextBlock first, CursorPositionInTextBlock last) {
    final block = page.getBlockById(first.blockId);
    if (block is! TextBlockEntity) return;

    final firstFlat = block.flatOffsetFromCursor(first.segmentIndex, first.offset);
    final lastFlat = block.flatOffsetFromCursor(last.segmentIndex, last.offset);

    if (firstFlat == lastFlat) return;

    final segs = List.of(block.segments);

    final (beforeLast, afterLast) = splitSegmentsAt(segs, lastFlat);
    final (beforeFirst, _) = splitSegmentsAt(beforeLast, firstFlat);

    final newSegs = [...beforeFirst, ...afterLast];
    final normalized = normalizeSegments(newSegs);

    block.segments.replaceRange(0, block.segments.length, normalized);
    block.hasContent = true;

    page.selection.value = SingleCursorSelectionEntity(cursorPos: block.cursorPosFromFlatOffset(firstFlat));
  }

  void _deleteSelectionMultiBlock(PageEntity page, CursorPositionInTextBlock first, CursorPositionInTextBlock last) {
    final firstBlock = page.getBlockById(first.blockId);
    final lastBlock = page.getBlockById(last.blockId);
    if (firstBlock is! TextBlockEntity || lastBlock is! TextBlockEntity) return;
    // Ancestor/descendant ranges or container blocks have undefined merge and
    // property semantics: refuse rather than merging a subtree into itself.
    if (firstBlock.children.isNotEmpty || lastBlock.children.isNotEmpty || _isAncestor(page, firstBlock, lastBlock) || _isAncestor(page, lastBlock, firstBlock)) {
      return;
    }

    final firstFlat = firstBlock.flatOffsetFromCursor(first.segmentIndex, first.offset);
    final lastFlat = lastBlock.flatOffsetFromCursor(last.segmentIndex, last.offset);

    final (keepBefore, _) = splitSegmentsAt(List.of(firstBlock.segments), firstFlat);

    final (_, keepAfter) = splitSegmentsAt(List.of(lastBlock.segments), lastFlat);

    final ids = page.flatBlockIds();
    final firstIdx = ids.indexOf(first.blockId);
    final lastIdx = ids.indexOf(last.blockId);
    for (var i = lastIdx - 1; i > firstIdx; i--) {
      page.removeBlock(ids[i]);
    }

    final mergedSegs = [...keepBefore, ...keepAfter];
    final normalized = normalizeSegments(mergedSegs);

    firstBlock.segments.replaceRange(0, firstBlock.segments.length, normalized);
    firstBlock.hasContent = true;
    page.removeBlock(lastBlock.id);

    page.selection.value = SingleCursorSelectionEntity(cursorPos: firstBlock.cursorPosFromFlatOffset(firstFlat));
  }

  static bool _isAncestor(PageEntity page, BlockEntity ancestor, BlockEntity node) {
    var current = node.parentId;
    final seen = <String>{};
    while (current != null && seen.add(current)) {
      if (current == ancestor.id) return true;
      current = page.getBlockById(current)?.parentId;
    }
    return false;
  }
}
