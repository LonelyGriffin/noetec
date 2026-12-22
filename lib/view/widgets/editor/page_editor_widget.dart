// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/user_input_system/user_input_service.dart';
import 'package:noetec/systems/user_input_system/user_raw_text_input_widget.dart';
import 'package:noetec/view/widgets/editor/block_editor_widget.dart';
import 'package:noetec/view/widgets/editor/text_block_render_widget.dart';
import 'package:watch_it/watch_it.dart';

class PageEditorWidget extends StatefulWidget {
  const PageEditorWidget({super.key, required this.pageId});

  final String pageId;

  @override
  State<PageEditorWidget> createState() => _PageEditorWidgetState();
}

class _PageEditorWidgetState extends State<PageEditorWidget> {
  late final FocusNode _focusNode;

  (String blockId, int segmentIndex, int offset)? _dragAnchor;
  PageEntity? _listenedPage;

  (String, int, int)? _lastTapHit;
  Duration _lastTapTime = Duration.zero;
  int _tapCount = 0;

  UserInputService get _inputService => di<UserInputService>();

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
  }

  @override
  void dispose() {
    _listenedPage?.structureVersion.removeListener(_onStructureChanged);
    _focusNode.dispose();
    super.dispose();
  }

  void _syncStructureListener(PageEntity? page) {
    if (identical(_listenedPage, page)) return;
    _listenedPage?.structureVersion.removeListener(_onStructureChanged);
    _listenedPage = page;
    _listenedPage?.structureVersion.addListener(_onStructureChanged);
  }

  void _onStructureChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final pageSystem = di<PageSystem>();
    final page = pageSystem.openPages[widget.pageId];
    _syncStructureListener(page);

    if (page == null) {
      return const SizedBox.shrink();
    }

    return GestureDetector(
      onTap: () => _focusNode.requestFocus(),
      behavior: HitTestBehavior.opaque,
      child: UserRawTextInputWidget(
        pageId: widget.pageId,
        focusNode: _focusNode,
        child: Listener(
          onPointerDown: _onPointerDown,
          onPointerMove: _onPointerMove,
          onPointerUp: _onPointerUp,
          child: ListView.builder(
            padding: const EdgeInsets.all(24),
            itemCount: page.rootBlocks.length,
            itemBuilder: (context, index) {
              final block = page.rootBlocks[index];
              if (block is TextBlockEntity) {
                return BlockEditorWidget(key: ValueKey(block.id), block: block, page: page);
              }
              return _UnsupportedBlockPlaceholder(key: ValueKey(block.id), block: block);
            },
          ),
        ),
      ),
    );
  }

  void _onPointerDown(PointerDownEvent event) {
    if (event.buttons & kPrimaryButton == 0) return;

    _focusNode.requestFocus();

    final hit = _hitTestTextBlock(event.position);
    if (hit == null) return;

    final (blockId, segmentIndex, offset) = hit;

    if (_inputService.shiftPressed) {
      _inputService.handleTextClick(widget.pageId, blockId, segmentIndex, offset);
    } else {
      final previous = _lastTapHit;
      final isConsecutive = previous != null && previous.$1 == blockId && previous.$2 == segmentIndex && event.timeStamp - _lastTapTime <= kDoubleTapTimeout;
      _tapCount = isConsecutive ? _tapCount + 1 : 1;
      _lastTapHit = hit;
      _lastTapTime = event.timeStamp;

      if (_tapCount == 2 || _tapCount == 3) {
        if (_selectWordOrBlock(blockId, segmentIndex, offset, wholeBlock: _tapCount == 3)) {
          _dragAnchor = null;
          return;
        }
      }
      _inputService.handleDragStart(widget.pageId, blockId, segmentIndex, offset);
    }
    _dragAnchor = hit;
  }

  bool _selectWordOrBlock(String blockId, int segmentIndex, int offset, {required bool wholeBlock}) {
    final page = di<PageSystem>().openPages[widget.pageId];
    final block = page?.getBlockById(blockId);
    if (page == null || block is! TextBlockEntity) return false;

    final text = block.computeAllSegmentsText();
    if (text.isEmpty) return false;
    final flatOffset = block.flatOffsetFromCursor(segmentIndex, offset);
    var (start, end) = wholeBlock ? (0, text.length) : block.wordBoundaryAt(flatOffset);
    if (!wholeBlock && start == end) {
      final index = flatOffset.clamp(0, text.length - 1);
      final runPattern = RegExp(RegExp(r'\w').hasMatch(text[index]) ? r'\w' : r'\s');
      var left = index;
      var right = index + 1;
      while (left > 0 && runPattern.hasMatch(text[left - 1])) {
        left--;
      }
      while (right < text.length && runPattern.hasMatch(text[right])) {
        right++;
      }
      (start, end) = (left, right);
    }

    page.selection.value = RangeSelectionEntity(anchor: block.cursorPosFromFlatOffset(start), extent: block.cursorPosFromFlatOffset(end));
    return true;
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (_dragAnchor == null) return;

    final hit = _hitTestTextBlock(event.position);
    if (hit == null) return;

    final (blockId, segmentIndex, offset) = hit;
    _inputService.handleDragUpdate(widget.pageId, blockId, segmentIndex, offset);
  }

  void _onPointerUp(PointerUpEvent event) {
    if (_dragAnchor == null) return;
    _dragAnchor = null;

    _inputService.handleDragEnd(widget.pageId);
  }

  @override
  void didUpdateWidget(covariant PageEditorWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageId != widget.pageId) {
      _syncStructureListener(null);
      _lastTapHit = null;
      _tapCount = 0;
    }
  }

  (String, int, int)? _hitTestTextBlock(Offset globalPosition) {
    final result = HitTestResult();
    final viewId = View.of(context).viewId;
    WidgetsBinding.instance.hitTestInView(result, globalPosition, viewId);

    for (final entry in result.path) {
      final target = entry.target;
      if (target is TextBlockRenderBox) {
        final localOffset = target.globalToLocal(globalPosition);
        final point = target.getPositionForLocalOffset(localOffset);
        if (point != null) {
          return (target.blockId, point.segmentIndex, point.offset);
        }
      }
    }
    return null;
  }
}

class _UnsupportedBlockPlaceholder extends StatelessWidget {
  const _UnsupportedBlockPlaceholder({required this.block, super.key});

  final BlockEntity block;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Text('Unsupported block: ${block.runtimeType}', style: Theme.of(context).textTheme.bodySmall),
    );
  }
}
