// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/systems/user_input_system/user_raw_text_input_widget.dart';
import 'package:noetec/view/widgets/content_panel/pages_panel.dart';
import 'package:noetec/view/widgets/editor/page_editor_widget.dart';
import 'package:noetec/view/widgets/editor/text_block_render_widget.dart';

Finder findCreateVaultButton() => find.widgetWithText(FilledButton, 'Create Vault');
Finder findOpenVaultButton() => find.widgetWithText(OutlinedButton, 'Open Vault');
Finder findVaultNameField() =>
    find.descendant(of: find.byType(AlertDialog), matching: find.byWidgetPredicate((widget) => widget is TextField && widget.decoration?.labelText == 'Vault name'));
Finder findDialogCreateButton() => find.widgetWithText(FilledButton, 'Create');
Finder findDialogCancelButton() => find.widgetWithText(TextButton, 'Cancel');

// Settings panel
Finder findOpenAnotherVaultButton() => find.widgetWithText(OutlinedButton, 'Open Another Vault');
Finder findDialogTextField(String label) =>
    find.descendant(of: find.byType(AlertDialog), matching: find.byWidgetPredicate((widget) => widget is TextField && widget.decoration?.labelText == label));

// Tab bar
Finder findTabWithTitle(String title) => find.ancestor(
  of: find.text(title),
  matching: find.byWidgetPredicate((widget) => widget is Container && widget.key is ValueKey<String> && (widget.key! as ValueKey<String>).value.startsWith('tab-')),
);

Finder findTabCloseButton(String title) => find.descendant(of: findTabWithTitle(title), matching: find.byIcon(Icons.close));

Finder findTabUnsavedIndicator(String title) => find.descendant(of: findTabWithTitle(title), matching: find.byIcon(Icons.circle));

// Pages panel
Finder findPageInPanel(String name) => find.descendant(of: find.byType(PagesPanel), matching: find.text(name));
Finder findNewPageButton() => find.byTooltip('New Page');
Finder findPageRenameField() => find.descendant(
  of: find.descendant(
    of: find.byType(PagesPanel),
    matching: find.byWidgetPredicate((widget) => widget.key is ValueKey<String> && (widget.key! as ValueKey<String>).value.startsWith('rename-')),
  ),
  matching: find.byType(TextField),
);

// Recent vaults
Finder findRecentVaultEntry(String name) => find.widgetWithText(ListTile, name);

// Rail panel buttons
Finder findPagesPanelButton() => find.byTooltip('Pages');
Finder findSettingsPanelButton() => find.byTooltip('Settings');

// Editor
Finder findEditorBlock([String? blockId]) => blockId == null
    ? find.descendant(of: find.byType(PageEditorWidget), matching: find.byType(TextBlockRenderWidget)).first
    : find.descendant(of: find.byType(PageEditorWidget), matching: find.byKey(Key(blockId)));

/// Focuses the editor without turning consecutive test steps into a double tap.
Future<void> ensureEditorFocused(WidgetTester tester) async {
  final focus = tester.widget<Focus>(find.descendant(of: find.byType(UserRawTextInputWidget), matching: find.byType(Focus)));
  if (focus.focusNode?.hasFocus ?? false) return;
  await tester.tap(findEditorBlock());
  await tester.pump();
}

Future<TestGesture> hoverOver(WidgetTester tester, Finder finder) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: Offset.zero);
  await gesture.moveTo(tester.getCenter(finder));
  await tester.pumpAndSettle();
  return gesture;
}

Future<void> hoverAway(WidgetTester tester, TestGesture gesture) async {
  await gesture.moveTo(Offset.zero);
  await tester.pumpAndSettle();
  await gesture.removePointer();
}
