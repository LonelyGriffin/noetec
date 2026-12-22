// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// ignore: depend_on_referenced_packages
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_format.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';

void main() {
  group('TextBlockEntity —', () {
    group('computeAllSegmentsText —', () {
      test('concatenates all segment texts', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [
            const TextSegment(text: 'Hello '),
            const FormattedSegment(text: 'bold', format: TextFormat.bold),
            const TextSegment(text: ' world'),
          ],
        );
        expect(block.computeAllSegmentsText(), 'Hello bold world');
      });
    });

    group('flatOffsetFromCursor —', () {
      test('returns offset within first segment', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [
            const TextSegment(text: 'abc'),
            const TextSegment(text: 'def'),
          ],
        );
        expect(block.flatOffsetFromCursor(0, 2), 2);
      });

      test('returns correct offset for second segment', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [
            const TextSegment(text: 'abc'),
            const TextSegment(text: 'def'),
          ],
        );
        expect(block.flatOffsetFromCursor(1, 1), 4);
      });
    });

    group('cursorPosFromFlatOffset —', () {
      test('returns position in first segment for small offset', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [
            const TextSegment(text: 'abc'),
            const TextSegment(text: 'def'),
          ],
        );
        final pos = block.cursorPosFromFlatOffset(2);
        expect(pos.blockId, 'b1');
        expect(pos.segmentIndex, 0);
        expect(pos.offset, 2);
      });

      test('returns position in second segment for larger offset', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [
            const TextSegment(text: 'abc'),
            const TextSegment(text: 'def'),
          ],
        );
        final pos = block.cursorPosFromFlatOffset(4);
        expect(pos.segmentIndex, 1);
        expect(pos.offset, 1);
      });

      test('returns end of last segment for total length', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [
            const TextSegment(text: 'abc'),
            const TextSegment(text: 'def'),
          ],
        );
        final pos = block.cursorPosFromFlatOffset(6);
        expect(pos.segmentIndex, 1);
        expect(pos.offset, 3);
      });
    });

    group('charPosFromFlatOffset —', () {
      test('returns position for valid offset', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [
            const TextSegment(text: 'abc'),
            const TextSegment(text: 'def'),
          ],
        );
        final pos = block.charPosFromFlatOffset(4);
        expect(pos, isNotNull);
        expect(pos!.segmentIndex, 1);
        expect(pos.offset, 1);
      });

      test('returns null for offset at total length', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [const TextSegment(text: 'abc')],
        );
        expect(block.charPosFromFlatOffset(3), isNull);
      });
    });

    group('wordBoundaryAt —', () {
      test('returns word boundaries for position inside word', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [const TextSegment(text: 'hello world')],
        );
        final (start, end) = block.wordBoundaryAt(2);
        expect(start, 0);
        expect(end, 5);
      });

      test('returns same position for non-word character', () {
        final block = TextBlockEntity(
          id: 'b1',
          segments: [const TextSegment(text: 'hello world')],
        );
        final (start, end) = block.wordBoundaryAt(5);
        expect(start, 5);
        expect(end, 5);
      });
    });

    group('snapshot —', () {
      test('copies mutable segments and props while preserving wireType and hasContent', () {
        final block = TextBlockEntity(
          id: 'b1',
          parentId: 'p1',
          segments: [const TextSegment(text: 'hello')],
          props: {'status': 'todo'},
          wireType: 'task',
          hasContent: false,
        );

        final copy = block.snapshot();
        block.segments.add(const TextSegment(text: ' later'));
        block.props!['status'] = 'done';

        expect(copy.id, 'b1');
        expect(copy.parentId, 'p1');
        expect(copy.wireType, 'task');
        expect(copy.hasContent, isFalse);
        expect(copy.computeAllSegmentsText(), 'hello');
        expect(copy.props, {'status': 'todo'});
      });
    });
  });
}
