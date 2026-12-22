// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/user_input_system/handlers/ime_input_handler.dart';
import 'package:noetec/systems/user_input_system/user_input_service.dart';
import 'package:noetec/systems/vault/vault_system.dart';

import '../../../helpers/test_fakes.dart';
import '../../../helpers/vault_runtime_harness.dart' show StubRegistryService, StubTrustStore, StubUserService;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late VaultSystem vaultSystem;
  late PageSystem pageSystem;
  late ImeInputHandler ime;

  setUp(() {
    vaultSystem = createTestVaultSystem();
    pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vaultSystem);
    ime = ImeInputHandler()..init(pageSystem);

    for (final entry in {
      'page-a': ['hello', 'world'],
      'page-b': ['foo', 'bar'],
    }.entries) {
      final page = PageEntity(id: entry.key);
      for (var i = 0; i < entry.value.length; i++) {
        page.addBlock(
          TextBlockEntity(
            id: '${entry.key}-b$i',
            segments: [TextSegment(text: entry.value[i])],
          ),
          i == 0 ? null : '${entry.key}-b${i - 1}',
        );
      }
      page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: '${entry.key}-b0', segmentIndex: 0, offset: 0));
      pageSystem.openPages[entry.key] = page;
    }
    pageSystem.activePageId.value = 'page-b';
  });

  tearDown(() {
    ime.dispose();
    pageSystem.dispose();
    vaultSystem.dispose();
  });

  CursorPositionInTextBlock currentCursor(String pageId) {
    final selection = pageSystem.openPages[pageId]!.selection.value as SingleCursorSelectionEntity;
    return selection.cursorPos as CursorPositionInTextBlock;
  }

  String blockText(String pageId, int index) {
    return (pageSystem.openPages[pageId]!.getBlockById('$pageId-b$index') as TextBlockEntity).computeAllSegmentsText();
  }

  group('ImeInputHandler —', () {
    test('syncImeState computes text and cursor for the requested page, not activePageId', () {
      final pageA = pageSystem.openPages['page-a']!;
      pageA.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'page-a-b1', segmentIndex: 0, offset: 3));

      ime.syncImeState('page-a');

      final state = ime.getImeState('page-a').value;
      expect(state.text, 'hello\nworld');
      expect(state.selection, const TextSelection.collapsed(offset: 9));
      expect(ime.getImeState('page-b').value.text, isEmpty);
    });

    test('insertion delta edits the requested page even when another page is active', () {
      pageSystem.openPages['page-a']!.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'page-a-b0', segmentIndex: 0, offset: 5));

      ime.handleTextDeltas('page-a', [
        const TextEditingDeltaInsertion(oldText: 'hello\nworld', textInserted: '!', insertionOffset: 5, selection: TextSelection.collapsed(offset: 6), composing: TextRange.empty),
      ]);

      expect(blockText('page-a', 0), 'hello!');
      expect(blockText('page-b', 0), 'foo');
      expect(currentCursor('page-a').offset, 6);
    });

    test('replacement in the second block maps global offsets past the newline to block-local offsets', () {
      ime.handleTextDeltas('page-b', [
        const TextEditingDeltaReplacement(
          oldText: 'foo\nbar',
          replacedRange: TextRange(start: 4, end: 6),
          replacementText: 'B',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange.empty,
        ),
      ]);

      expect(blockText('page-b', 0), 'foo');
      expect(blockText('page-b', 1), 'Br');
      expect(currentCursor('page-b').blockId, 'page-b-b1');
      expect(currentCursor('page-b').offset, 1);
      expect(ime.getImeState('page-b').value.text, 'foo\nBr');
      expect(ime.getImeState('page-b').value.selection, const TextSelection.collapsed(offset: 5));
    });

    test('replacement spanning the newline separator merges the affected blocks', () {
      ime.handleTextDeltas('page-b', [
        const TextEditingDeltaReplacement(
          oldText: 'foo\nbar',
          replacedRange: TextRange(start: 2, end: 5),
          replacementText: 'X',
          selection: TextSelection.collapsed(offset: 3),
          composing: TextRange.empty,
        ),
      ]);

      final pageB = pageSystem.openPages['page-b']!;
      expect(pageB.rootBlocks, hasLength(1));
      expect(blockText('page-b', 0), 'foXar');
      expect(currentCursor('page-b').offset, 3);
    });

    test('non-text update maps global offsets before, on, and after the newline separator', () {
      for (final (global, blockIndex, local) in [(3, 0, 3), (4, 1, 0), (6, 1, 2)]) {
        ime.handleTextDeltas('page-b', [
          TextEditingDeltaNonTextUpdate(
            oldText: 'foo\nbar',
            selection: TextSelection.collapsed(offset: global),
            composing: TextRange.empty,
          ),
        ]);
        expect(currentCursor('page-b').blockId, 'page-b-b$blockIndex');
        expect(currentCursor('page-b').offset, local);
      }

      ime.handleTextDeltas('page-b', [
        const TextEditingDeltaNonTextUpdate(oldText: 'foo\nbar', selection: TextSelection(baseOffset: 2, extentOffset: 5), composing: TextRange.empty),
      ]);
      final range = pageSystem.openPages['page-b']!.selection.value as RangeSelectionEntity;
      expect(range.anchor, const CursorPositionInTextBlock(blockId: 'page-b-b0', segmentIndex: 0, offset: 2));
      expect(range.extent, const CursorPositionInTextBlock(blockId: 'page-b-b1', segmentIndex: 0, offset: 1));
    });

    test('clearPage disposes the cached IME notifier', () {
      final state = ime.getImeState('page-a');
      ime.clearPage('page-a');
      expect(() => state.addListener(() {}), throwsA(isA<AssertionError>()));
      expect(identical(ime.getImeState('page-a'), state), isFalse);
    });

    test('out-of-range and negative IME offsets are rejected without clamping and cache is refreshed', () {
      final pageB = pageSystem.openPages['page-b']!;
      pageB.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'page-b-b0', segmentIndex: 0, offset: 1));
      ime.syncImeState('page-b');

      ime.handleTextDeltas('page-b', [const TextEditingDeltaNonTextUpdate(oldText: 'foo\nbar', selection: TextSelection.collapsed(offset: 99), composing: TextRange.empty)]);
      expect(currentCursor('page-b').offset, 1);

      ime.handleTextDeltas('page-b', [
        const TextEditingDeltaReplacement(
          oldText: 'foo\nbar',
          replacedRange: TextRange(start: 0, end: 99),
          replacementText: 'X',
          selection: TextSelection.collapsed(offset: 1),
          composing: TextRange.empty,
        ),
      ]);
      expect(blockText('page-b', 0), 'foo');
      expect(blockText('page-b', 1), 'bar');
      expect(ime.getImeState('page-b').value.text, 'foo\nbar');
      expect(ime.getImeState('page-b').value.selection, const TextSelection.collapsed(offset: 1));
    });

    test('UserInputService clears the page IME state on pageClosed and cancels its subscription on dispose', () async {
      final deviceService = FakeDeviceService();
      final index = IndexSystem(spawnWorkerIsolate: false);
      final sync = VaultRuntimeAdapter(
        vaultSystem: vaultSystem,
        indexSystem: index,
        registry: StubRegistryService(),
        userService: StubUserService(const UserIdentity(userId: 'user', name: 'Owner', publicKey: 'public'), 'private'),
        deviceService: deviceService,
        trustStore: StubTrustStore('owner'),
        crypto: CryptoServiceImpl(),
        idService: IdServiceImpl(),
        hlcService: HlcServiceImpl(vaultSystem, deviceService),
      );
      final persistence = PersistenceSystem(pageSystem: pageSystem, sync: sync, vaultSystem: vaultSystem);
      final service = UserInputService(pageSystem, persistence);

      final state = service.getImeState('page-a');
      pageSystem.closePage('page-a');
      expect(() => state.addListener(() {}), throwsA(isA<AssertionError>()));

      final stateB = service.getImeState('page-b');
      service.dispose();
      pageSystem.closePage('page-b');
      expect(() => stateB.addListener(() {}), throwsA(isA<AssertionError>()));

      await persistence.dispose();
      await sync.dispose();
      await index.dispose();
    });
  });
}
