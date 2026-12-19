// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:listen_it/listen_it.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/selection.dart';

/// Block kinds of the page-file-format-v3 model
/// (docs/archive/contracts/page-file-format-v3.md §3, §4, §5).
enum TextBlockKind { paragraph, heading, list, item, quote, thematicBreak, code, opaque, table }

class TextBlockEntity extends BlockEntity {
  final ListNotifier<TextSegment> segments;

  /// Record `props` carried by this block's metadata record (§4). Unknown keys
  /// are preserved verbatim and re-emitted on serialization.
  final Map<String, Object?>? props;

  /// This block's kind; plain text blocks are [TextBlockKind.paragraph].
  final TextBlockKind kind;

  /// The stable WIRE block type stored and merged by sync v3 ('paragraph',
  /// 'task', an unknown remote type, ...). The editor never invents it: it
  /// round-trips what the projection/journal carried, so an unrelated text
  /// edit cannot retype a block. Editor-created blocks default to
  /// 'paragraph'.
  final String wireType;

  /// Heading level 1–6 (§3); meaningful for [TextBlockKind.heading].
  final int headingLevel;

  /// Item task state (§3): `ordinary`, `unchecked`, or `checked`.
  final String taskState;

  /// Item-only metadata: the id of this item's first paragraph record (§4).
  final String? firstChildId;

  /// Item-only metadata: optional `props` of the `first` record (§4).
  final Map<String, Object?>? firstProps;

  /// List-only metadata: ordered/unordered kind and starting number (§3).
  final bool listOrdered;
  final int listStart;

  /// Code info string; empty for indented code (§3).
  final String codeInfo;

  /// CommonMark code text content including trailing LFs (§3).
  final String codeText;

  /// Whether this code block is fenced (§3); indented code blocks have an
  /// empty info string and a different canonical serialization.
  final bool codeFenced;

  /// Opaque framing token (§8.1).
  final String? opaqueBoundary;

  /// Opaque payload: the exact source between the paired boundary records (§8.1).
  final String opaquePayload;

  /// Table-only metadata (§3): row-major ordered content block ids per cell;
  /// an empty cell is an empty list, an empty content block appears as its id.
  final List<List<List<String>>> tableCells;

  /// Table-only metadata (§3): per-column alignment: `left`, `none`,
  /// `right`, or `center`.
  final List<String> tableAlignments;

  TextBlockEntity({
    required super.id,
    super.parentId,
    List<TextSegment>? segments,
    this.props,
    this.kind = TextBlockKind.paragraph,
    this.wireType = 'paragraph',
    this.headingLevel = 1,
    this.taskState = 'ordinary',
    this.firstChildId,
    this.firstProps,
    this.listOrdered = false,
    this.listStart = 1,
    this.codeInfo = '',
    this.codeText = '',
    this.codeFenced = true,
    this.opaqueBoundary,
    this.opaquePayload = '',
    this.tableCells = const [],
    this.tableAlignments = const [],
    // Defensive copy: callers may hand in fixed or unmodifiable lists (the
    // markdown parser does), while `segments` is live mutable editor state.
  }) : segments = ListNotifier(
         data: [
           ...(segments ?? const [TextSegment(text: '')]),
         ],
       );

  /// Deep copy of this block: the segments notifier, `props`/`firstProps`,
  /// and the nested table cell lists are all fresh instances, so later edits
  /// to either side never leak into the other. Segments themselves are
  /// immutable and are shared. The copy keeps the same live `ListNotifier`
  /// semantics — it owns an independent mutable segment list.
  TextBlockEntity snapshot() => TextBlockEntity(
    id: id,
    parentId: parentId,
    segments: segments.toList(),
    props: props == null ? null : Map.of(props!),
    kind: kind,
    wireType: wireType,
    headingLevel: headingLevel,
    taskState: taskState,
    firstChildId: firstChildId,
    firstProps: firstProps == null ? null : Map.of(firstProps!),
    listOrdered: listOrdered,
    listStart: listStart,
    codeInfo: codeInfo,
    codeText: codeText,
    codeFenced: codeFenced,
    opaqueBoundary: opaqueBoundary,
    opaquePayload: opaquePayload,
    tableCells: [
      for (final row in tableCells) [for (final cell in row) List.of(cell)],
    ],
    tableAlignments: List.of(tableAlignments),
  );

  String computeAllSegmentsText() {
    final buffer = StringBuffer();
    for (final segment in segments) {
      buffer.write(segment.text);
    }
    return buffer.toString();
  }

  int flatOffsetFromCursor(int segmentIndex, int offset) {
    var flatOffset = 0;
    for (var i = 0; i < segmentIndex && i < segments.length; i++) {
      flatOffset += segments[i].text.length;
    }
    return flatOffset + offset;
  }

  CursorPositionInTextBlock cursorPosFromFlatOffset(int flatOffset) {
    var remaining = flatOffset;
    for (var i = 0; i < segments.length; i++) {
      final segLen = segments[i].text.length;
      if (remaining <= segLen) {
        return CursorPositionInTextBlock(blockId: id, segmentIndex: i, offset: remaining);
      }
      remaining -= segLen;
    }
    return CursorPositionInTextBlock(blockId: id, segmentIndex: segments.length - 1, offset: segments.last.text.length);
  }

  ({int segmentIndex, int offset})? charPosFromFlatOffset(int flatOffset) {
    var remaining = flatOffset;
    for (var i = 0; i < segments.length; i++) {
      final segLen = segments[i].text.length;
      if (remaining < segLen) {
        return (segmentIndex: i, offset: remaining);
      }
      remaining -= segLen;
    }
    return null;
  }

  (int, int) wordBoundaryAt(int flatOffset) {
    final fullText = computeAllSegmentsText();
    if (fullText.isEmpty) return (0, 0);

    final clampedOffset = flatOffset.clamp(0, fullText.length);

    final wordRegex = RegExp(r'\w+');
    for (final match in wordRegex.allMatches(fullText)) {
      if (match.start <= clampedOffset && clampedOffset < match.end) {
        return (match.start, match.end);
      }
    }

    return (clampedOffset, clampedOffset);
  }

  @override
  void dispose() {
    segments.dispose();
    super.dispose();
  }
}
