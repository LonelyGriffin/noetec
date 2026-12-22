// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'selection.dart';

sealed class PageEditAction {
  String get blockId;
  const PageEditAction();
}

final class InsertTextAction extends PageEditAction {
  @override
  final String blockId;
  final int flatOffset;
  final String text;

  const InsertTextAction({required this.blockId, required this.flatOffset, required this.text});
}

final class DeleteTextBackAction extends PageEditAction {
  @override
  final String blockId;
  final int flatOffset;

  const DeleteTextBackAction({required this.blockId, required this.flatOffset});
}

final class DeleteTextForwardAction extends PageEditAction {
  @override
  final String blockId;
  final int flatOffset;

  const DeleteTextForwardAction({required this.blockId, required this.flatOffset});
}

final class BlockSplitAction extends PageEditAction {
  @override
  final String blockId;
  final int splitOffset;

  /// The ID of the new block created by the split. The ID is assigned ONCE
  /// when the live action is created and is part of the action data, so a
  /// replayed action (WAL recovery) reproduces the same block identity
  /// instead of generating a fresh random ID.
  final String newBlockId;

  const BlockSplitAction({required this.blockId, required this.splitOffset, required this.newBlockId});
}

final class ReplaceTextAction extends PageEditAction {
  @override
  final String blockId;
  final int flatStart;
  final int flatEnd;
  final String replacement;

  const ReplaceTextAction({required this.blockId, required this.flatStart, required this.flatEnd, required this.replacement});
}

final class DeleteSelectionAction extends PageEditAction {
  @override
  final String blockId;

  /// The ordered deleted range captured when the selection was deleted.
  /// Replay removes exactly this range from the action data; without it the
  /// current UI selection would be consulted, which is empty after a reload.
  final CursorPositionInTextBlock? anchor;
  final CursorPositionInTextBlock? extent;

  const DeleteSelectionAction({required this.blockId, this.anchor, this.extent});
}

final class PasteTextAction extends PageEditAction {
  @override
  final String blockId;
  final String clipboardContent;
  final int flatOffset;

  const PasteTextAction({required this.blockId, required this.clipboardContent, required this.flatOffset});
}
