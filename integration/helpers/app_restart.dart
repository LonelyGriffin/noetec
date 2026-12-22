// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/app/configure_di.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/vault/vault_system.dart';

import 'in_memory_secure_key_store.dart';
import 'in_memory_settings_service.dart';
import 'pump_test_app.dart';
import 'pump_until.dart';
import 'test_file_system_service.dart';
import 'widget_finders.dart';

Future<void> shutdownTestApp(WidgetTester tester) async {
  if (GetIt.instance.isRegistered<VaultSystem>() && GetIt.instance<VaultSystem>().currentVault.value != null) {
    GetIt.instance<VaultSystem>().closeVaultCommand.run();
    await pumpUntil(tester, () => GetIt.instance<VaultSystem>().currentVault.value == null, what: 'vault to close before app reset');
  }
  await tester.pumpWidget(const SizedBox.shrink());
  await GetIt.instance.reset();
}

Future<void> sendCtrlShortcut(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

Future<void> saveWithCtrlS(WidgetTester tester, {String pageTitle = 'welcome'}) async {
  await tester.tap(findEditorBlock());
  await tester.pump();
  await sendCtrlShortcut(tester, LogicalKeyboardKey.keyS);
  await pumpUntil(tester, () => findTabUnsavedIndicator(pageTitle).evaluate().isEmpty, what: '$pageTitle save to complete');
}

Future<void> saveActivePageWithCtrlS(WidgetTester tester) async {
  final pageId = GetIt.instance<PageSystem>().activePageId.value!;
  await tester.tap(findEditorBlock());
  await tester.pump();
  await sendCtrlShortcut(tester, LogicalKeyboardKey.keyS);
  await pumpUntil(tester, () => GetIt.instance<PersistenceSystem>().saveStateOf(pageId).value.state == PageSaveState.clean, what: 'active page $pageId to save');
}

Future<void> startTestApp(WidgetTester tester, TestFileSystemService fileSystem, InMemorySettingsService settings, InMemorySecureKeyStore secureKeyStore) async {
  await configureDI(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore);
  await GetIt.instance<VaultSystem>().init();
  await pumpTestApp(tester);
  await tester.pumpAndSettle();
}

Future<void> recreateApp(
  WidgetTester tester,
  TestFileSystemService fileSystem,
  InMemorySettingsService settings,
  InMemorySecureKeyStore secureKeyStore, {
  bool graceful = true,
}) async {
  if (graceful) {
    await shutdownTestApp(tester);
  } else {
    // Skip vault-close hooks, but dispose resources so the test can restart.
    await tester.pumpWidget(const SizedBox.shrink());
    await GetIt.instance.reset();
  }
  await startTestApp(tester, fileSystem, settings, secureKeyStore);
}

Future<void> openRecentVault(WidgetTester tester, String name, String vaultRoot) async {
  await tester.tap(findRecentVaultEntry(name));
  await pumpUntilVaultOpen(tester, expectedPath: vaultRoot);
}

String activePageText() {
  final page = GetIt.instance<PageSystem>().getActivePage()!;
  return [
    for (final block in page.rootBlocks)
      if (block is TextBlockEntity) block.computeAllSegmentsText(),
  ].join('\n');
}

void expectNoPendingRecovery() {
  expect(GetIt.instance<VaultRuntimeAdapter>().recoveryPending.value, isFalse);
}
