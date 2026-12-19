// ignore: depend_on_referenced_packages
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/page.dart';

class MutableBlock extends BlockEntity {
  MutableBlock({required super.id, super.parentId, List<BlockEntity>? children}) : super(children: children ?? []);
}

void main() {
  group('DocumentEntity.addBlock', () {
    PageEntity newDoc() => PageEntity(id: 'doc', relativePath: 'pages/doc.noetec.json');

    test('inserts blocks at the requested positions', () {
      final doc = newDoc();
      final b1 = MutableBlock(id: 'b1');
      final b2 = MutableBlock(id: 'b2');
      final parent = MutableBlock(id: 'parent');
      final c1 = MutableBlock(id: 'c1', parentId: 'parent');
      final c2 = MutableBlock(id: 'c2', parentId: 'parent');

      doc.addBlock(b1, null); // root at the beginning
      doc.addBlock(b2, 'b1'); // root after a specified block
      doc.addBlock(parent, null); // root at the beginning again
      doc.addBlock(c1, null); // child at the beginning
      doc.addBlock(c2, 'c1'); // child after a specified sibling

      expect(doc.rootBlocks, [parent, b1, b2]);
      expect(parent.children, [c1, c2]);
      expect(doc.blocks['c2'], c2);
    });

    test('throws when parent block does not exist', () {
      final doc = newDoc();
      final child = MutableBlock(id: 'child', parentId: 'missing');

      expect(() => doc.addBlock(child, null), throwsA(isA<ArgumentError>()));
      expect(doc.blocks, isEmpty);
    });
  });

  group('DocumentEntity.removeBlock', () {
    PageEntity newDoc() => PageEntity(id: 'doc', relativePath: 'pages/doc.noetec.json');

    test('removes root and child blocks', () {
      final doc = newDoc();
      final parent = MutableBlock(id: 'parent');
      final child = MutableBlock(id: 'child', parentId: 'parent');

      doc.addBlock(parent, null);
      doc.addBlock(child, null);
      doc.removeBlock('child');

      expect(parent.children, isEmpty);
      expect(doc.blocks['child'], isNull);
      expect(doc.blocks['parent'], isNotNull);

      doc.removeBlock('parent');
      expect(doc.rootBlocks, isEmpty);
      expect(doc.blocks, isEmpty);

      // Unknown ids are a no-op.
      doc.removeBlock('nonexistent');
      expect(doc.blocks, isEmpty);
    });

    test('recursively removes block and all descendants', () {
      final doc = newDoc();
      final parent = MutableBlock(id: 'parent');
      final child1 = MutableBlock(id: 'c1', parentId: 'parent');
      final child2 = MutableBlock(id: 'c2', parentId: 'parent');
      final grandchild = MutableBlock(id: 'gc', parentId: 'c1');

      doc.addBlock(parent, null);
      doc.addBlock(child1, null);
      doc.addBlock(child2, null);
      doc.addBlock(grandchild, null);

      doc.removeBlock('parent');

      expect(doc.rootBlocks, isEmpty);
      expect(doc.blocks, isEmpty);
    });

    test('removes only target block and its children, not siblings', () {
      final doc = newDoc();
      final parent = MutableBlock(id: 'parent');
      final c1 = MutableBlock(id: 'c1', parentId: 'parent');
      final c2 = MutableBlock(id: 'c2', parentId: 'parent');

      doc.addBlock(parent, null);
      doc.addBlock(c1, null);
      doc.addBlock(c2, null);
      doc.removeBlock('c1');

      expect(parent.children, [c2]);
      expect(doc.blocks['c1'], isNull);
      expect(doc.blocks['c2'], isNotNull);
    });
  });

  group('DocumentEntity.flatBlockIds', () {
    test('returns depth-first order across roots and nesting', () {
      final doc = PageEntity(id: 'doc', relativePath: 'pages/doc.noetec.json');
      final p1 = MutableBlock(id: 'p1');
      final p2 = MutableBlock(id: 'p2');
      final c1 = MutableBlock(id: 'c1', parentId: 'p1');
      final gc = MutableBlock(id: 'gc', parentId: 'c1');
      final c2 = MutableBlock(id: 'c2', parentId: 'p2');

      doc.addBlock(p1, null);
      doc.addBlock(p2, 'p1');
      doc.addBlock(c1, null);
      doc.addBlock(gc, null);
      doc.addBlock(c2, null);

      expect(doc.flatBlockIds(), ['p1', 'c1', 'gc', 'p2', 'c2']);
    });
  });
}
