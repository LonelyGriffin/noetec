// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/selection.dart';

class MutableBlock extends BlockEntity {
  MutableBlock({required super.id, super.parentId, List<BlockEntity>? children}) : super(children: children ?? []);
}

void main() {
  group('PageEntity.addBlock —', () {
    PageEntity newPage() => PageEntity(id: 'page');

    test('inserts blocks at the requested positions', () {
      final page = newPage();
      final b1 = MutableBlock(id: 'b1');
      final b2 = MutableBlock(id: 'b2');
      final parent = MutableBlock(id: 'parent');
      final c1 = MutableBlock(id: 'c1', parentId: 'parent');
      final c2 = MutableBlock(id: 'c2', parentId: 'parent');

      page.addBlock(b1, null);
      page.addBlock(b2, 'b1');
      page.addBlock(parent, null);
      page.addBlock(c1, null);
      page.addBlock(c2, 'c1');

      expect(page.rootBlocks, [parent, b1, b2]);
      expect(parent.children, [c1, c2]);
      expect(page.blocks['c2'], c2);
    });

    test('throws when parent block does not exist', () {
      final page = newPage();
      final child = MutableBlock(id: 'child', parentId: 'missing');

      expect(() => page.addBlock(child, null), throwsA(isA<ArgumentError>()));
      expect(page.blocks, isEmpty);
    });
  });

  group('PageEntity.removeBlock —', () {
    PageEntity newPage() => PageEntity(id: 'page');

    test('removes root and child blocks; unknown ids are a no-op', () {
      final page = newPage();
      final parent = MutableBlock(id: 'parent');
      final child = MutableBlock(id: 'child', parentId: 'parent');

      page.addBlock(parent, null);
      page.addBlock(child, null);
      page.removeBlock('child');

      expect(parent.children, isEmpty);
      expect(page.blocks['child'], isNull);
      expect(page.blocks['parent'], isNotNull);

      page.removeBlock('parent');
      expect(page.rootBlocks, isEmpty);
      expect(page.blocks, isEmpty);

      page.removeBlock('nonexistent');
      expect(page.blocks, isEmpty);
    });

    test('recursively removes block and all descendants', () {
      final page = newPage();
      final parent = MutableBlock(id: 'parent');
      final child1 = MutableBlock(id: 'c1', parentId: 'parent');
      final child2 = MutableBlock(id: 'c2', parentId: 'parent');
      final grandchild = MutableBlock(id: 'gc', parentId: 'c1');

      page.addBlock(parent, null);
      page.addBlock(child1, null);
      page.addBlock(child2, null);
      page.addBlock(grandchild, null);

      page.removeBlock('parent');

      expect(page.rootBlocks, isEmpty);
      expect(page.blocks, isEmpty);
    });

    test('removes only target block and its children, not siblings', () {
      final page = newPage();
      final parent = MutableBlock(id: 'parent');
      final c1 = MutableBlock(id: 'c1', parentId: 'parent');
      final c2 = MutableBlock(id: 'c2', parentId: 'parent');

      page.addBlock(parent, null);
      page.addBlock(c1, null);
      page.addBlock(c2, null);
      page.removeBlock('c1');

      expect(parent.children, [c2]);
      expect(page.blocks['c1'], isNull);
      expect(page.blocks['c2'], isNotNull);
    });
  });

  group('PageEntity.flatBlockIds —', () {
    test('returns depth-first order across roots and nesting', () {
      final page = PageEntity(id: 'page');
      final p1 = MutableBlock(id: 'p1');
      final p2 = MutableBlock(id: 'p2');
      final c1 = MutableBlock(id: 'c1', parentId: 'p1');
      final gc = MutableBlock(id: 'gc', parentId: 'c1');
      final c2 = MutableBlock(id: 'c2', parentId: 'p2');

      page.addBlock(p1, null);
      page.addBlock(p2, 'p1');
      page.addBlock(c1, null);
      page.addBlock(gc, null);
      page.addBlock(c2, null);

      expect(page.flatBlockIds(), ['p1', 'c1', 'gc', 'p2', 'c2']);
    });
  });

  group('PageEntity structureVersion —', () {
    test('notifies on add, remove, reparent, and reorder without breaking segment or selection notifiers', () {
      final page = PageEntity(id: 'page-1');
      var notifications = 0;
      page.structureVersion.addListener(() => notifications++);

      final parent = TextBlockEntity(id: 'parent');
      final childA = TextBlockEntity(id: 'a', parentId: 'parent');
      final childB = TextBlockEntity(id: 'b', parentId: 'parent');

      page.addBlock(parent, null);
      page.addBlock(childA, null);
      page.addBlock(childB, 'a');
      expect(notifications, 3);
      expect(page.flatBlockIds(), ['parent', 'a', 'b']);

      // Reorder 'b' before 'a' through addBlockAt.
      page.addBlockAt(childB, 0);
      expect(notifications, 4);
      expect(parent.children.map((b) => b.id).toList(), ['b', 'a']);

      // Reparent 'a' to the page root.
      final moved = TextBlockEntity(id: 'a', parentId: null);
      page.removeBlock('a');
      page.addBlock(moved, null);
      expect(notifications, 6);

      // Segment text changes notify segments, not structureVersion.
      final beforeSegmentEdit = notifications;
      parent.segments.replaceRange(0, parent.segments.length, [const TextSegment(text: 'edited')]);
      expect(parent.segments.value.single.text, 'edited');
      expect(notifications, beforeSegmentEdit);

      // Selection changes notify selection independently.
      var selectionNotifications = 0;
      page.selection.addListener(() => selectionNotifications++);
      page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'parent', segmentIndex: 0, offset: 1));
      expect(selectionNotifications, 1);
      expect(notifications, beforeSegmentEdit);

      page.removeBlock('parent');
      expect(page.getBlockById('b'), isNull);
      expect(notifications, beforeSegmentEdit + 1);
    });

    test('reparent with a duplicate ID without prior remove detaches the old instance without disposing it', () {
      final page = PageEntity(id: 'page-1');
      final p1 = TextBlockEntity(id: 'p1');
      final p2 = TextBlockEntity(id: 'p2');
      final oldChild = TextBlockEntity(id: 'child', parentId: 'p1');
      p1.children.add(oldChild);
      page.addBlock(p1, null);
      page.addBlock(p2, 'p1');
      page.blocks['child'] = oldChild;

      final newChild = TextBlockEntity(id: 'child', parentId: 'p2');
      page.addBlock(newChild, null);

      expect(p1.children, isEmpty);
      expect(p2.children.map((b) => b.id).toList(), ['child']);
      expect(page.flatBlockIds(), ['p1', 'p2', 'child']);
      expect(page.getBlockById('child'), same(newChild));
      expect(() => oldChild.segments.addListener(() {}), returnsNormally);
    });

    test('removeBlock disposes the removed block and its subtree', () {
      final page = PageEntity(id: 'page-1');
      final parent = TextBlockEntity(id: 'parent');
      final child = TextBlockEntity(id: 'child', parentId: 'parent');
      parent.children.add(child);
      page.addBlock(parent, null);
      page.blocks['child'] = child;

      page.removeBlock('parent');

      expect(() => parent.segments.addListener(() {}), throwsA(isA<AssertionError>()));
      expect(() => child.segments.addListener(() {}), throwsA(isA<AssertionError>()));
    });

    test('dispose disposes nested blocks once and is idempotent', () {
      final page = PageEntity(id: 'page-1');
      final parent = TextBlockEntity(id: 'parent');
      parent.children.add(TextBlockEntity(id: 'child', parentId: 'parent'));
      page.addBlock(parent, null);
      page.blocks['child'] = parent.children.single;

      page.dispose();
      page.dispose();
    });
  });
}
