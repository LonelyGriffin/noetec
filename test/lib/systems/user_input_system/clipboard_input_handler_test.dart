// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/user_input_system/handlers/clipboard_input_handler.dart';
import 'package:noetec/systems/user_input_system/handlers/ime_input_handler.dart';
import 'package:noetec/systems/vault/vault_system.dart';

import '../../../helpers/test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late VaultSystem vaultSystem;
  late PageSystem pageSystem;
  late ClipboardInputHandler clipboardHandler;

  setUp(() {
    vaultSystem = createTestVaultSystem();
    pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vaultSystem);
    final ime = ImeInputHandler()..init(pageSystem);
    clipboardHandler = ClipboardInputHandler()..init(pageSystem, ime);

    for (final id in ['page-a', 'page-b']) {
      final page = PageEntity(id: id);
      page.addBlock(
        TextBlockEntity(
          id: '$id-block',
          segments: const [TextSegment(text: 'hello')],
        ),
        null,
      );
      page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: '$id-block', segmentIndex: 0, offset: 5));
      pageSystem.openPages[id] = page;
    }
    pageSystem.activePageId.value = 'page-a';
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
    pageSystem.dispose();
    vaultSystem.dispose();
  });

  test('async paste applies to the page and selection captured before the clipboard await', () async {
    final clipboardResult = Completer<MethodCall?>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        await clipboardResult.future;
        return <String, dynamic>{'text': 'world'};
      }
      return null;
    });

    final pending = clipboardHandler.handlePaste();

    // User switches to another page while the OS clipboard read is in flight.
    pageSystem.activePageId.value = 'page-b';
    final pageB = pageSystem.openPages['page-b']!;
    pageB.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'page-b-block', segmentIndex: 0, offset: 0));

    clipboardResult.complete(null);
    await pending;

    final pageA = pageSystem.openPages['page-a']!;
    expect((pageA.getBlockById('page-a-block') as TextBlockEntity).computeAllSegmentsText(), 'helloworld');
    expect((pageB.getBlockById('page-b-block') as TextBlockEntity).computeAllSegmentsText(), 'hello');
    expect((pageB.selection.value as SingleCursorSelectionEntity).cursorPos, const CursorPositionInTextBlock(blockId: 'page-b-block', segmentIndex: 0, offset: 0));
  });

  test('async paste into a page closed during the await is dropped safely', () async {
    final clipboardResult = Completer<MethodCall?>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        await clipboardResult.future;
        return <String, dynamic>{'text': 'world'};
      }
      return null;
    });

    final pending = clipboardHandler.handlePaste();
    pageSystem.closePage('page-a');
    clipboardResult.complete(null);

    await pending;
    expect(pageSystem.openPages.containsKey('page-a'), isFalse);
  });

  test('background copy and cut target the requested pageId instead of activePage', () async {
    Map<String, dynamic>? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = Map<String, dynamic>.from(call.arguments as Map);
      }
      return null;
    });

    final pageA = pageSystem.openPages['page-a']!;
    final pageB = pageSystem.openPages['page-b']!;
    pageA.selection.value = const RangeSelectionEntity(
      anchor: CursorPositionInTextBlock(blockId: 'page-a-block', segmentIndex: 0, offset: 0),
      extent: CursorPositionInTextBlock(blockId: 'page-a-block', segmentIndex: 0, offset: 4),
    );
    pageB.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'page-b-block', segmentIndex: 0, offset: 0));
    pageSystem.activePageId.value = 'page-b';

    clipboardHandler.handleCopy(pageId: 'page-a');
    expect(copied?['text'], 'hell');

    clipboardHandler.handleCut(pageId: 'page-a');
    expect(copied?['text'], 'hell');
    expect((pageA.getBlockById('page-a-block') as TextBlockEntity).computeAllSegmentsText(), 'o');
    expect((pageB.getBlockById('page-b-block') as TextBlockEntity).computeAllSegmentsText(), 'hello');
  });

  test('stale paste is dropped when the selection changes during the clipboard await', () async {
    final clipboardResult = Completer<MethodCall?>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        await clipboardResult.future;
        return <String, dynamic>{'text': 'world'};
      }
      return null;
    });

    final pending = clipboardHandler.handlePaste(pageId: 'page-a');
    pageSystem.openPages['page-a']!.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'page-a-block', segmentIndex: 0, offset: 0));
    clipboardResult.complete(null);
    await pending;

    expect((pageSystem.openPages['page-a']!.getBlockById('page-a-block') as TextBlockEntity).computeAllSegmentsText(), 'hello');
  });
}
