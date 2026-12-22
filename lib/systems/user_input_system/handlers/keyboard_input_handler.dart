// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/user_input_system/handlers/clipboard_input_handler.dart';
import 'package:noetec/systems/user_input_system/handlers/ime_input_handler.dart';

class KeyboardInputHandler {
  static final Logger _log = Logger('KeyboardInputHandler');

  final HardwareKeyboard _hardwareKeyboard;

  late final PageSystem _pageSystem;
  late final PersistenceSystem _persistence;
  late final ImeInputHandler _ime;
  late final ClipboardInputHandler _clipboard;

  KeyboardInputHandler({HardwareKeyboard? hardwareKeyboard}) : _hardwareKeyboard = hardwareKeyboard ?? HardwareKeyboard.instance;

  Set<LogicalKeyboardKey> get _pressedKeys => _hardwareKeyboard.logicalKeysPressed;

  bool get ctrlPressed => _isControlPressed(_pressedKeys);
  bool get shiftPressed => _isShiftPressed(_pressedKeys);
  bool get altPressed => _isAltPressed(_pressedKeys);
  bool get metaPressed => _isMetaPressed(_pressedKeys);

  static bool _isControlPressed(Set<LogicalKeyboardKey> keys) => keys.contains(LogicalKeyboardKey.controlLeft) || keys.contains(LogicalKeyboardKey.controlRight);

  static bool _isShiftPressed(Set<LogicalKeyboardKey> keys) => keys.contains(LogicalKeyboardKey.shiftLeft) || keys.contains(LogicalKeyboardKey.shiftRight);

  static bool _isAltPressed(Set<LogicalKeyboardKey> keys) =>
      keys.contains(LogicalKeyboardKey.altLeft) || keys.contains(LogicalKeyboardKey.altRight) || keys.contains(LogicalKeyboardKey.altGraph);

  static bool _isMetaPressed(Set<LogicalKeyboardKey> keys) => keys.contains(LogicalKeyboardKey.metaLeft) || keys.contains(LogicalKeyboardKey.metaRight);

  void init(PageSystem pageSystem, PersistenceSystem persistence, ImeInputHandler ime, ClipboardInputHandler clipboard) {
    _pageSystem = pageSystem;
    _persistence = persistence;
    _ime = ime;
    _clipboard = clipboard;
  }

  void handleKeyEvent(String pageId, KeyDownEvent event) {
    _handleKey(pageId, event);
  }

  void handleKeyRepeat(String pageId, KeyRepeatEvent event) {
    _handleKey(pageId, event);
  }

  void handleKeyUp(KeyUpEvent event) {
    // Modifier state is read directly from HardwareKeyboard, which already
    // removes released keys (and resets on focus loss) before dispatching.
  }

  void _handleKey(String pageId, KeyEvent event) {
    final key = event.logicalKey;
    final pressed = _pressedKeys;
    // On Windows/Linux AltGr arrives as Ctrl+AltRight (or LogicalKeyboardKey.altGraph)
    // and produces printable characters rather than Ctrl shortcuts. On Apple
    // platforms Ctrl+Option is an ordinary shortcut combination, not AltGr.
    final isApple = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    final isAltGr =
        pressed.contains(LogicalKeyboardKey.altGraph) || (!isApple && pressed.contains(LogicalKeyboardKey.altRight) && pressed.contains(LogicalKeyboardKey.controlLeft));
    final hasShift = _isShiftPressed(pressed);
    final hasShortcutModifier = !isAltGr && (_isControlPressed(pressed) || _isMetaPressed(pressed));

    if (hasShortcutModifier) {
      if (key == LogicalKeyboardKey.keyS) {
        _handleSave(pageId);
        return;
      }
      if (key == LogicalKeyboardKey.keyA) {
        _clipboard.handleSelectAll(pageId: pageId);
        return;
      }
      if (key == LogicalKeyboardKey.keyC) {
        _clipboard.handleCopy(pageId: pageId);
        return;
      }
      if (key == LogicalKeyboardKey.keyX) {
        _clipboard.handleCut(pageId: pageId);
        return;
      }
      if (key == LogicalKeyboardKey.keyV) {
        unawaited(
          _clipboard.handlePaste(pageId: pageId).catchError((Object error, StackTrace stackTrace) {
            _log.warning('clipboard paste failed', error, stackTrace);
          }),
        );
        return;
      }
    }

    if (!hasShortcutModifier) {
      final character = switch (event) {
        KeyDownEvent(:final character) => character,
        KeyRepeatEvent(:final character) => character,
        _ => null,
      };
      // When a DeltaTextInputClient connection is attached, the platform IME
      // already delivers text as TextEditingDeltas; inserting event.character
      // here as well would duplicate every keystroke.
      if (!_ime.deltaClientAttached && character != null && character.isNotEmpty && !_isControlCharacter(character)) {
        _handleHardwareCharacterInput(pageId, character);
        return;
      }
    }

    if (key == LogicalKeyboardKey.backspace) {
      _handleBackspace(pageId);
      return;
    }
    if (key == LogicalKeyboardKey.delete) {
      _handleDelete(pageId);
      return;
    }
    if (key == LogicalKeyboardKey.enter) {
      _handleEnter(pageId);
      return;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (hasShift) {
        _pageSystem.selection.extendSelection(CursorMoveDirection.left, pageId: pageId);
      } else {
        _pageSystem.selection.moveCursor(CursorMoveDirection.left, pageId: pageId);
      }
      _ime.syncImeState(pageId);
      return;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      if (hasShift) {
        _pageSystem.selection.extendSelection(CursorMoveDirection.right, pageId: pageId);
      } else {
        _pageSystem.selection.moveCursor(CursorMoveDirection.right, pageId: pageId);
      }
      _ime.syncImeState(pageId);
      return;
    }
  }

  void _handleSave(String pageId) {
    unawaited(
      _persistence.savePage(pageId).catchError((Object error, StackTrace stackTrace) {
        _log.warning('save of $pageId failed', error, stackTrace);
      }),
    );
  }

  void _handleHardwareCharacterInput(String pageId, String character) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    if (page.selection.value is RangeSelectionEntity) {
      _pageSystem.editing.deleteSelection(pageId: pageId);
    }

    final currentSelection = page.selection.value;
    if (currentSelection is! SingleCursorSelectionEntity) return;

    final cursor = currentSelection.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final flatOffset = block.flatOffsetFromCursor(cursor.segmentIndex, cursor.offset);

    _pageSystem.editing.insertText(flatOffset, character, pageId: pageId);

    _ime.syncImeState(pageId);
  }

  void _handleBackspace(String pageId) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    final selection = page.selection.value;

    if (selection is RangeSelectionEntity) {
      _pageSystem.editing.deleteSelection(pageId: pageId);
      _ime.syncImeState(pageId);
      return;
    }

    if (selection is! SingleCursorSelectionEntity) return;

    final cursor = selection.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final flatOffset = block.flatOffsetFromCursor(cursor.segmentIndex, cursor.offset);

    _pageSystem.editing.deleteTextBack(flatOffset, pageId: pageId);

    _ime.syncImeState(pageId);
  }

  void _handleDelete(String pageId) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    final selection = page.selection.value;

    if (selection is RangeSelectionEntity) {
      _pageSystem.editing.deleteSelection(pageId: pageId);
      _ime.syncImeState(pageId);
      return;
    }

    if (selection is! SingleCursorSelectionEntity) return;

    final cursor = selection.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final flatOffset = block.flatOffsetFromCursor(cursor.segmentIndex, cursor.offset);

    _pageSystem.editing.deleteTextForward(flatOffset, pageId: pageId);

    _ime.syncImeState(pageId);
  }

  void _handleEnter(String pageId) {
    final page = _pageSystem.openPages[pageId];
    if (page == null) return;

    final selection = page.selection.value;

    if (selection is RangeSelectionEntity) {
      _pageSystem.editing.deleteSelection(pageId: pageId);
    }

    final currentSelection = page.selection.value;
    if (currentSelection is! SingleCursorSelectionEntity) return;

    final cursor = currentSelection.cursorPos;
    if (cursor is! CursorPositionInTextBlock) return;

    final block = page.getBlockById(cursor.blockId);
    if (block is! TextBlockEntity) return;

    final flatOffset = block.flatOffsetFromCursor(cursor.segmentIndex, cursor.offset);

    _pageSystem.editing.splitBlock(flatOffset, pageId: pageId);

    _ime.syncImeState(pageId);
  }

  static bool _isControlCharacter(String char) {
    if (char.isEmpty) return true;
    final code = char.codeUnitAt(0);
    return code < 0x20 || code == 0x7F;
  }
}
