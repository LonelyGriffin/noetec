// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/page_edit_action.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/vault/vault_system.dart';

import '../../../helpers/test_fakes.dart';

void main() {
  late PageSystem pageSystem;
  late VaultSystem vaultSystem;

  setUp(() {
    vaultSystem = createTestVaultSystem();
    pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vaultSystem);
    final page = PageEntity(id: 'page-1');
    pageSystem.openPages['page-1'] = page;
    pageSystem.activePageId.value = 'page-1';
  });

  tearDown(() {
    pageSystem.dispose();
    vaultSystem.dispose();
  });

  void addTextBlock(String id, String text) {
    final block = TextBlockEntity(
      id: id,
      segments: [TextSegment(text: text)],
    );
    final page = pageSystem.getActivePage()!;
    page.addBlock(block, page.rootBlocks.isNotEmpty ? page.rootBlocks.last.id : null);
    page.blocks[id] = block;
  }

  void setCursor(String blockId, int segmentIndex, int offset) {
    pageSystem.getActivePage()!.selection.value = SingleCursorSelectionEntity(
      cursorPos: CursorPositionInTextBlock(blockId: blockId, segmentIndex: segmentIndex, offset: offset),
    );
  }

  group('PageEditingSubsystem —', () {
    group('insertText —', () {
      test('inserts text at cursor position and moves the cursor', () {
        addTextBlock('b1', 'hello');
        setCursor('b1', 0, 5);

        pageSystem.editing.insertText(5, ' world');

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello world');

        final selection = pageSystem.getActivePage()!.selection.value;
        final cursor = (selection as SingleCursorSelectionEntity).cursorPos as CursorPositionInTextBlock;
        expect(cursor.offset, 11);
      });

      test('does nothing without active page', () {
        pageSystem.closePage('page-1');
        pageSystem.editing.insertText(0, 'x');
      });
    });

    group('deleteTextBack —', () {
      test('deletes character before cursor', () {
        addTextBlock('b1', 'abc');
        setCursor('b1', 0, 2);

        pageSystem.editing.deleteTextBack(2);

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'ac');
      });

      test('does nothing at start of first block', () {
        addTextBlock('b1', 'abc');
        setCursor('b1', 0, 0);

        pageSystem.editing.deleteTextBack(0);

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'abc');
      });
    });

    group('deleteTextForward —', () {
      test('deletes character after cursor', () {
        addTextBlock('b1', 'abc');
        setCursor('b1', 0, 1);

        pageSystem.editing.deleteTextForward(1);

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'ac');
      });

      test('does nothing at end of last block', () {
        addTextBlock('b1', 'abc');
        setCursor('b1', 0, 3);

        pageSystem.editing.deleteTextForward(3);

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'abc');
      });
    });

    group('splitBlock —', () {
      test('splits block at offset and moves cursor to start of new block', () {
        addTextBlock('b1', 'abcdef');
        setCursor('b1', 0, 3);

        pageSystem.editing.splitBlock(3);

        final page = pageSystem.getActivePage()!;
        expect(page.rootBlocks.length, 2);

        final first = page.getBlockById('b1') as TextBlockEntity;
        expect(first.computeAllSegmentsText(), 'abc');

        final newBlockId = page.rootBlocks.last.id;
        final second = page.getBlockById(newBlockId) as TextBlockEntity;
        expect(second.computeAllSegmentsText(), 'def');

        final selection = page.selection.value;
        final cursor = (selection as SingleCursorSelectionEntity).cursorPos as CursorPositionInTextBlock;
        expect(cursor.blockId, newBlockId);
        expect(cursor.offset, 0);
      });
    });

    group('split and merge spec rules —', () {
      test('split retains ID, props, and wireType on the first block; new block gets new ID, empty props, and preserved wireType', () {
        final page = pageSystem.getActivePage()!;
        final task = TextBlockEntity(
          id: 'task-1',
          wireType: 'task',
          props: const {'status': 'open'},
          segments: const [TextSegment(text: 'abcd')],
        );
        page.addBlock(task, null);
        setCursor('task-1', 0, 2);

        pageSystem.editing.splitBlock(2);

        expect(page.rootBlocks, hasLength(2));
        final first = page.rootBlocks[0] as TextBlockEntity;
        expect(first.id, 'task-1');
        expect(first.wireType, 'task');
        expect(first.props, {'status': 'open'});
        expect(first.computeAllSegmentsText(), 'ab');

        final second = page.rootBlocks[1] as TextBlockEntity;
        expect(second.id, isNot('task-1'));
        expect(second.wireType, 'task');
        expect(second.props ?? const {}, isEmpty);
        expect(second.computeAllSegmentsText(), 'cd');
      });

      test('merge does not join blocks from different parents or recurse into children', () {
        final page = pageSystem.getActivePage()!;
        final r1 = TextBlockEntity(
          id: 'r1',
          segments: const [TextSegment(text: 'r1')],
        );
        final c1 = TextBlockEntity(
          id: 'c1',
          parentId: 'r1',
          segments: const [TextSegment(text: 'c1')],
        );
        final r2 = TextBlockEntity(
          id: 'r2',
          segments: const [TextSegment(text: 'r2')],
        );
        final c2 = TextBlockEntity(
          id: 'c2',
          parentId: 'r2',
          segments: const [TextSegment(text: 'c2')],
        );
        r1.children.add(c1);
        r2.children.add(c2);
        page.addBlock(r1, null);
        page.blocks['c1'] = c1;
        page.addBlock(r2, 'r1');
        page.blocks['c2'] = c2;

        // Backspace at start of r2 would previously merge r2 into c1 (flat DFS neighbor).
        setCursor('r2', 0, 0);
        pageSystem.editing.deleteTextBack(0);
        expect(page.getBlockById('r2'), isNotNull);
        expect(page.getBlockById('c1'), isNotNull);
        expect(page.getBlockById('r2')!.children.map((b) => b.id), ['c2']);

        // Forward delete at end of r1 would previously merge r1 with c1.
        setCursor('r1', 0, 2);
        pageSystem.editing.deleteTextForward(2);
        expect(page.getBlockById('r1')!.children.map((b) => b.id), ['c1']);
        expect(page.getBlockById('c1')!.children, isEmpty);

        // Backspace at start of c1 would previously merge c1 into r1.
        setCursor('c1', 0, 0);
        pageSystem.editing.deleteTextBack(0);
        expect(page.getBlockById('r1')!.children.map((b) => b.id), ['c1']);
      });

      test('merge rejects blocks with different wireType', () {
        final page = pageSystem.getActivePage()!;
        page.addBlock(
          TextBlockEntity(
            id: 'b1',
            segments: const [TextSegment(text: 'ab')],
          ),
          null,
        );
        page.addBlock(
          TextBlockEntity(
            id: 'b2',
            wireType: 'task',
            segments: const [TextSegment(text: 'cd')],
          ),
          'b1',
        );

        setCursor('b2', 0, 0);
        pageSystem.editing.deleteTextBack(0);
        expect(page.rootBlocks, hasLength(2));
        expect((page.getBlockById('b2') as TextBlockEntity).computeAllSegmentsText(), 'cd');

        setCursor('b1', 0, 2);
        pageSystem.editing.deleteTextForward(2);
        expect(page.rootBlocks, hasLength(2));
      });

      test('ancestor/descendant multi-block selection is safely rejected without detaching the cursor', () {
        final page = pageSystem.getActivePage()!;
        final parent = TextBlockEntity(
          id: 'parent',
          segments: const [TextSegment(text: 'parent')],
        );
        final child = TextBlockEntity(
          id: 'child',
          parentId: 'parent',
          segments: const [TextSegment(text: 'child')],
        );
        parent.children.add(child);
        page.addBlock(parent, null);
        page.blocks['child'] = child;

        page.selection.value = const RangeSelectionEntity(
          anchor: CursorPositionInTextBlock(blockId: 'parent', segmentIndex: 0, offset: 1),
          extent: CursorPositionInTextBlock(blockId: 'child', segmentIndex: 0, offset: 2),
        );
        pageSystem.editing.deleteSelection();

        expect(page.getBlockById('parent'), same(parent));
        expect(page.getBlockById('child'), same(child));
        expect(parent.computeAllSegmentsText(), 'parent');
        expect(child.computeAllSegmentsText(), 'child');
        final selection = page.selection.value as RangeSelectionEntity;
        final extent = selection.extent as CursorPositionInTextBlock;
        expect(page.getBlockById(extent.blockId), isNotNull);
      });

      test('merge refuses to retire a block with unresolved properties', () {
        final page = pageSystem.getActivePage()!;
        page.addBlock(
          TextBlockEntity(
            id: 'b1',
            segments: const [TextSegment(text: 'ab')],
          ),
          null,
        );
        page.addBlock(
          TextBlockEntity(
            id: 'b2',
            props: const {'status': 'todo'},
            segments: const [TextSegment(text: 'cd')],
          ),
          'b1',
        );

        setCursor('b2', 0, 0);
        pageSystem.editing.deleteTextBack(0);
        expect(page.rootBlocks, hasLength(2));

        setCursor('b1', 0, 2);
        pageSystem.editing.deleteTextForward(2);
        expect(page.rootBlocks, hasLength(2));
        expect((page.getBlockById('b2') as TextBlockEntity).props, {'status': 'todo'});
      });
    });

    group('replaceText —', () {
      test('replaces range with new text', () {
        addTextBlock('b1', 'hello world');
        setCursor('b1', 0, 5);

        pageSystem.editing.replaceText(5, 11, ' Dart');

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello Dart');
      });
    });

    group('deleteSelection —', () {
      test('deletes selected range within single block', () {
        addTextBlock('b1', 'hello world');
        final page = pageSystem.getActivePage()!;
        page.selection.value = const RangeSelectionEntity(
          anchor: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5),
          extent: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11),
        );

        pageSystem.editing.deleteSelection();

        final block = page.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello');
      });

      test('does nothing for single cursor selection', () {
        addTextBlock('b1', 'hello');
        setCursor('b1', 0, 3);

        pageSystem.editing.deleteSelection();

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello');
      });
    });

    group('applyAction — recovery replay', () {
      test('InsertTextAction inserts text at the flat offset', () {
        addTextBlock('b1', 'hello');

        pageSystem.editing.applyAction('page-1', const InsertTextAction(blockId: 'b1', flatOffset: 5, text: ' world'));

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello world');
      });

      test('DeleteTextBackAction deletes the character before the flat offset', () {
        addTextBlock('b1', 'abc');

        pageSystem.editing.applyAction('page-1', const DeleteTextBackAction(blockId: 'b1', flatOffset: 2));

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'ac');
      });

      test('DeleteTextForwardAction deletes the character at the flat offset', () {
        addTextBlock('b1', 'abc');

        pageSystem.editing.applyAction('page-1', const DeleteTextForwardAction(blockId: 'b1', flatOffset: 1));

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'ac');
      });

      test('BlockSplitAction keeps the original block id on the first result and places the action-carried id right after it (deterministic replay identity)', () {
        addTextBlock('b1', 'abcdef');

        pageSystem.editing.applyAction('page-1', const BlockSplitAction(blockId: 'b1', splitOffset: 3, newBlockId: 'split-replay-id'));

        final page = pageSystem.getActivePage()!;
        expect(page.rootBlocks.length, 2);

        final first = page.rootBlocks[0];
        expect(first.id, 'b1');
        expect((first as TextBlockEntity).computeAllSegmentsText(), 'abc');

        final second = page.rootBlocks[1];
        expect(second.id, 'split-replay-id');
        expect((second as TextBlockEntity).computeAllSegmentsText(), 'def');
      });

      test('ReplaceTextAction replaces the flat range', () {
        addTextBlock('b1', 'hello world');

        pageSystem.editing.applyAction('page-1', const ReplaceTextAction(blockId: 'b1', flatStart: 5, flatEnd: 11, replacement: ' Dart'));

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello Dart');
      });

      test('PasteTextAction inserts the clipboard content at the flat offset', () {
        addTextBlock('b1', 'hello');

        pageSystem.editing.applyAction('page-1', const PasteTextAction(blockId: 'b1', clipboardContent: ' world', flatOffset: 5));

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello world');
      });

      test('DeleteTextBackAction at offset zero merges into the previous block: survivor keeps its id, retired block is removed, cursor at the junction (§Block operations)', () {
        addTextBlock('b1', 'ab');
        addTextBlock('b2', 'cd');

        pageSystem.editing.applyAction('page-1', const DeleteTextBackAction(blockId: 'b2', flatOffset: 0));

        final page = pageSystem.getActivePage()!;
        expect(page.rootBlocks, hasLength(1));
        expect(page.getBlockById('b2'), isNull);

        final survivor = page.getBlockById('b1') as TextBlockEntity;
        expect(survivor.computeAllSegmentsText(), 'abcd');

        final selection = page.selection.value as SingleCursorSelectionEntity;
        final cursor = selection.cursorPos as CursorPositionInTextBlock;
        expect(cursor.blockId, 'b1');
        expect(cursor.offset, 2);
      });

      test('DeleteSelectionAction removes the selected range on replay (§Save and recovery)', () {
        addTextBlock('b1', 'hello world');
        pageSystem.getActivePage()!.selection.value = const RangeSelectionEntity(
          anchor: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5),
          extent: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11),
        );

        pageSystem.editing.applyAction('page-1', const DeleteSelectionAction(blockId: 'b1'));

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello');
      });
    });

    group('WAL replay semantics —', () {
      test('DeleteSelectionAction replays the captured range without any UI selection (§Save and recovery)', () {
        addTextBlock('b1', 'hello world');
        pageSystem.getActivePage()!.selection.value = const NoSelectionEntity();

        pageSystem.editing.applyAction(
          'page-1',
          const DeleteSelectionAction(
            blockId: 'b1',
            anchor: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5),
            extent: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11),
          ),
        );

        final block = pageSystem.getActivePage()!.getBlockById('b1') as TextBlockEntity;
        expect(block.computeAllSegmentsText(), 'hello');
      });

      test('DeleteSelectionAction replays a multi-block range from the captured cursors (§Save and recovery)', () {
        addTextBlock('b1', 'ab');
        addTextBlock('b2', 'cd');
        pageSystem.getActivePage()!.selection.value = const NoSelectionEntity();

        pageSystem.editing.applyAction(
          'page-1',
          const DeleteSelectionAction(
            blockId: 'b1',
            anchor: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 1),
            extent: CursorPositionInTextBlock(blockId: 'b2', segmentIndex: 0, offset: 1),
          ),
        );

        final page = pageSystem.getActivePage()!;
        expect(page.rootBlocks, hasLength(1));
        expect(page.getBlockById('b2'), isNull);
        expect((page.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText(), 'ad');
      });
    });

    group('live operation WAL capture —', () {
      test('deleteTextBack at block start records the merge in the dispatcher', () {
        final dispatched = <PageEditAction>[];
        pageSystem.actionDispatcher.addListener((pageId, action) => dispatched.add(action));
        addTextBlock('b1', 'ab');
        addTextBlock('b2', 'cd');
        setCursor('b2', 0, 0);

        pageSystem.editing.deleteTextBack(0);

        expect(dispatched, hasLength(1));
        expect(dispatched.first, isA<DeleteTextBackAction>());
        final action = dispatched.first as DeleteTextBackAction;
        expect(action.blockId, 'b2');
        expect(action.flatOffset, 0);

        final page = pageSystem.getActivePage()!;
        expect(page.rootBlocks, hasLength(1));
        expect((page.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText(), 'abcd');
      });

      test('deleteTextForward at block end records the merge in the dispatcher', () {
        final dispatched = <PageEditAction>[];
        pageSystem.actionDispatcher.addListener((pageId, action) => dispatched.add(action));
        addTextBlock('b1', 'ab');
        addTextBlock('b2', 'cd');
        setCursor('b1', 0, 2);

        pageSystem.editing.deleteTextForward(2);

        expect(dispatched, hasLength(1));
        expect(dispatched.first, isA<DeleteTextForwardAction>());
        final action = dispatched.first as DeleteTextForwardAction;
        expect(action.blockId, 'b1');
        expect(action.flatOffset, 2);

        final page = pageSystem.getActivePage()!;
        expect(page.rootBlocks, hasLength(1));
        expect((page.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText(), 'abcd');
      });

      test('deleteSelection captures the ordered range in the dispatched action', () {
        final dispatched = <PageEditAction>[];
        pageSystem.actionDispatcher.addListener((pageId, action) => dispatched.add(action));
        addTextBlock('b1', 'ab');
        addTextBlock('b2', 'cd');
        // Reversed anchor/extent: the captured range must be document-ordered.
        pageSystem.getActivePage()!.selection.value = const RangeSelectionEntity(
          anchor: CursorPositionInTextBlock(blockId: 'b2', segmentIndex: 0, offset: 1),
          extent: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 1),
        );

        pageSystem.editing.deleteSelection();

        expect(dispatched, hasLength(1));
        final action = dispatched.first as DeleteSelectionAction;
        expect(action.blockId, 'b1');
        expect(action.anchor, const CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 1));
        expect(action.extent, const CursorPositionInTextBlock(blockId: 'b2', segmentIndex: 0, offset: 1));
      });
    });
  });
}
