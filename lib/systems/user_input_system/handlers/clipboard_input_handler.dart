// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/services.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/user_input_system/handlers/ime_input_handler.dart';

class ClipboardInputHandler {
  late final PageSystem _pageSystem;
  late final ImeInputHandler _ime;

  void init(PageSystem pageSystem, ImeInputHandler ime) {
    _pageSystem = pageSystem;
    _ime = ime;
  }

  void handleSelectAll({String? pageId}) {
    final page = pageId != null ? _pageSystem.openPages[pageId] : _pageSystem.getActivePage();
    if (page == null) return;

    _pageSystem.selection.selectAll(pageId: page.id);
    _ime.syncImeState(page.id);
  }

  void handleCopy({String? pageId}) {
    final page = pageId != null ? _pageSystem.openPages[pageId] : _pageSystem.getActivePage();
    if (page == null) return;

    final text = _pageSystem.clipboard.extractSelectionText(pageId: page.id);
    if (text == null) return;

    Clipboard.setData(ClipboardData(text: text));
  }

  void handleCut({String? pageId}) {
    final page = pageId != null ? _pageSystem.openPages[pageId] : _pageSystem.getActivePage();
    if (page == null) return;

    final text = _pageSystem.clipboard.extractSelectionText(pageId: page.id);
    if (text == null) return;

    Clipboard.setData(ClipboardData(text: text));

    _pageSystem.editing.deleteSelection(pageId: page.id);
    _ime.syncImeState(page.id);
  }

  Future<void> handlePaste({String? pageId}) async {
    final page = pageId != null ? _pageSystem.openPages[pageId] : _pageSystem.getActivePage();
    if (page == null) return;

    // Capture the target before the platform round-trip: the user may switch
    // pages, move the cursor, or edit while the clipboard read is in flight.
    final capturedSelection = page.selection.value;
    final data = await Clipboard.getData('text/plain');
    final text = data?.text;
    if (text == null || text.isEmpty) return;

    if (!identical(_pageSystem.openPages[page.id], page)) return;
    if (page.selection.value != capturedSelection) return;

    _pageSystem.clipboard.paste(text, pageId: page.id, selection: capturedSelection);
    _ime.syncImeState(page.id);
  }
}
