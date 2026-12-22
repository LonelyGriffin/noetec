// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/foundation.dart';

enum CursorMoveDirection { left, right }

@immutable
abstract class SelectionEntity {
  const SelectionEntity();
}

@immutable
class NoSelectionEntity extends SelectionEntity {
  const NoSelectionEntity();
}

@immutable
class RangeSelectionEntity extends SelectionEntity {
  final PageCursorPosition anchor;
  final PageCursorPosition extent;

  const RangeSelectionEntity({required this.anchor, required this.extent});

  @override
  bool operator ==(Object other) => identical(this, other) || (other is RangeSelectionEntity && other.anchor == anchor && other.extent == extent);

  @override
  int get hashCode => Object.hash(anchor, extent);
}

@immutable
class SingleCursorSelectionEntity extends SelectionEntity {
  final PageCursorPosition cursorPos;

  const SingleCursorSelectionEntity({required this.cursorPos});

  @override
  bool operator ==(Object other) => identical(this, other) || (other is SingleCursorSelectionEntity && other.cursorPos == cursorPos);

  @override
  int get hashCode => cursorPos.hashCode;
}

@immutable
sealed class PageCursorPosition {
  final String blockId;
  const PageCursorPosition({required this.blockId});

  @override
  bool operator ==(Object other);

  @override
  int get hashCode;
}

@immutable
class CursorPositionInTextBlock extends PageCursorPosition {
  final int segmentIndex;
  final int offset;

  const CursorPositionInTextBlock({required super.blockId, required this.segmentIndex, required this.offset});

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;

    return other is CursorPositionInTextBlock && other.blockId == blockId && other.segmentIndex == segmentIndex && other.offset == offset;
  }

  @override
  int get hashCode => blockId.hashCode ^ segmentIndex.hashCode ^ offset.hashCode;
}
