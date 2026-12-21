// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/foundation.dart';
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
import 'package:noetec/systems/user_input_system/handlers/clipboard_input_handler.dart';
import 'package:noetec/systems/user_input_system/handlers/ime_input_handler.dart';
import 'package:noetec/systems/user_input_system/handlers/keyboard_input_handler.dart';
import 'package:noetec/systems/vault/vault_system.dart';

import '../../../helpers/test_fakes.dart';
import '../../../helpers/vault_runtime_harness.dart' show StubRegistryService, StubTrustStore, StubUserService;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HardwareKeyboard hardwareKeyboard;
  late VaultSystem vaultSystem;
  late PageSystem pageSystem;
  late ImeInputHandler ime;
  late ClipboardInputHandler clipboard;
  late KeyboardInputHandler keyboardHandler;
  late PersistenceSystem persistence;
  late IndexSystem index;
  late VaultRuntimeAdapter sync;
  late FakeDeviceService deviceService;

  const pageId = 'page-kb';

  setUp(() {
    hardwareKeyboard = HardwareKeyboard();
    vaultSystem = createTestVaultSystem();
    pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vaultSystem);
    deviceService = FakeDeviceService();
    index = IndexSystem(spawnWorkerIsolate: false);
    sync = VaultRuntimeAdapter(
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
    persistence = PersistenceSystem(pageSystem: pageSystem, sync: sync, vaultSystem: vaultSystem);

    ime = ImeInputHandler()..init(pageSystem);
    clipboard = ClipboardInputHandler()..init(pageSystem, ime);
    keyboardHandler = KeyboardInputHandler(hardwareKeyboard: hardwareKeyboard)..init(pageSystem, persistence, ime, clipboard);

    final page = PageEntity(id: pageId);
    page.addBlock(
      TextBlockEntity(
        id: 'b1',
        segments: const [TextSegment(text: 'ab')],
      ),
      null,
    );
    page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 1));
    pageSystem.openPages[pageId] = page;
    pageSystem.activePageId.value = pageId;
  });

  tearDown(() async {
    await persistence.dispose();
    await sync.dispose();
    await index.dispose();
    pageSystem.dispose();
    vaultSystem.dispose();
    hardwareKeyboard.clearState();
  });

  void dispatch(KeyEvent event) {
    hardwareKeyboard.handleKeyEvent(event);
    switch (event) {
      case KeyDownEvent():
        keyboardHandler.handleKeyEvent(pageId, event);
      case KeyRepeatEvent():
        keyboardHandler.handleKeyRepeat(pageId, event);
      case KeyUpEvent():
        keyboardHandler.handleKeyUp(event);
    }
  }

  KeyDownEvent down(LogicalKeyboardKey logical, PhysicalKeyboardKey physical, {String? character}) =>
      KeyDownEvent(logicalKey: logical, physicalKey: physical, character: character, timeStamp: Duration.zero);

  KeyUpEvent up(LogicalKeyboardKey logical, PhysicalKeyboardKey physical) => KeyUpEvent(logicalKey: logical, physicalKey: physical, timeStamp: Duration.zero);

  String text() => (pageSystem.openPages[pageId]!.getBlockById('b1') as TextBlockEntity).computeAllSegmentsText();

  group('KeyboardInputHandler —', () {
    test('tracks left and right Shift and Ctrl independently without sticky flags', () {
      dispatch(down(LogicalKeyboardKey.shiftLeft, PhysicalKeyboardKey.shiftLeft));
      dispatch(down(LogicalKeyboardKey.shiftRight, PhysicalKeyboardKey.shiftRight));
      expect(keyboardHandler.shiftPressed, isTrue);

      dispatch(up(LogicalKeyboardKey.shiftLeft, PhysicalKeyboardKey.shiftLeft));
      expect(keyboardHandler.shiftPressed, isTrue, reason: 'right Shift is still held');

      dispatch(up(LogicalKeyboardKey.shiftRight, PhysicalKeyboardKey.shiftRight));
      expect(keyboardHandler.shiftPressed, isFalse);

      dispatch(down(LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft));
      dispatch(down(LogicalKeyboardKey.controlRight, PhysicalKeyboardKey.controlRight));
      dispatch(up(LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft));
      expect(keyboardHandler.ctrlPressed, isTrue);
      dispatch(up(LogicalKeyboardKey.controlRight, PhysicalKeyboardKey.controlRight));
      expect(keyboardHandler.ctrlPressed, isFalse);
    });

    test('AltGr (Ctrl+AltRight) inserts the produced character instead of triggering a Ctrl shortcut', () {
      dispatch(down(LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft));
      dispatch(down(LogicalKeyboardKey.altRight, PhysicalKeyboardKey.altRight));
      dispatch(down(LogicalKeyboardKey.keyQ, PhysicalKeyboardKey.keyQ, character: '@'));

      expect(text(), 'a@b');
    });

    test('skips event.character insertion while a DeltaTextInputClient connection is attached', () {
      ime.deltaClientAttached = true;
      dispatch(down(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyA, character: 'a'));
      expect(text(), 'ab');

      ime.deltaClientAttached = false;
      dispatch(down(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyA, character: 'a'));
      expect(text(), 'aab');
    });

    test('macOS Ctrl+Option is a shortcut modifier, not AltGr', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      Map<String, dynamic>? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = Map<String, dynamic>.from(call.arguments as Map);
        }
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      pageSystem.openPages[pageId]!.selection.value = const RangeSelectionEntity(
        anchor: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 0),
        extent: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 1),
      );

      dispatch(down(LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft));
      dispatch(down(LogicalKeyboardKey.altRight, PhysicalKeyboardKey.altRight));
      dispatch(down(LogicalKeyboardKey.keyC, PhysicalKeyboardKey.keyC, character: 'ç'));

      expect(copied?['text'], 'a');
      expect(text(), 'ab');
    });

    test('Ctrl+A and Ctrl+X sync the IME state exactly once', () {
      var updates = 0;
      ime.onPlatformImeUpdateNeeded = () => updates++;
      pageSystem.openPages[pageId]!.selection.value = const RangeSelectionEntity(
        anchor: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 0),
        extent: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 1),
      );

      dispatch(down(LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft));
      dispatch(down(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyA));
      expect(updates, 1);

      dispatch(down(LogicalKeyboardKey.keyX, PhysicalKeyboardKey.keyX));
      expect(updates, 2);
    });

    test('HardwareKeyboard focus-loss reset clears pressed modifiers', () {
      dispatch(down(LogicalKeyboardKey.shiftLeft, PhysicalKeyboardKey.shiftLeft));
      expect(keyboardHandler.shiftPressed, isTrue);
      hardwareKeyboard.clearState();
      expect(keyboardHandler.shiftPressed, isFalse);
    });

    test('Ctrl+S handles an unbound-storage save failure without an unhandled async error', () async {
      persistence.saveStateOf(pageId);
      persistence.markDirty(pageId);
      dispatch(down(LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft));
      dispatch(down(LogicalKeyboardKey.keyS, PhysicalKeyboardKey.keyS));
      await Future<void>.delayed(Duration.zero);
      expect(persistence.saveStateOf(pageId).value.state, PageSaveState.error);
    });
  });
}
