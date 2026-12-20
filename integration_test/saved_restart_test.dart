// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/app/configure_di.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:path/path.dart' as p;

import 'helpers/app_restart.dart';
import 'helpers/in_memory_secure_key_store.dart';
import 'helpers/in_memory_settings_service.dart';
import 'helpers/pump_test_app.dart';
import 'helpers/pump_until.dart';
import 'helpers/test_file_system_service.dart';
import 'helpers/vault_flows.dart';
import 'helpers/vault_folder_fixture.dart';
import 'helpers/widget_finders.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('saved text survives full application recreation without recovery', (tester) async {
    final fileSystem = TestFileSystemService();
    final settings = InMemorySettingsService();
    final secureKeyStore = InMemorySecureKeyStore();
    final parentDir = await VaultFolderFixture.createEmpty();
    fileSystem.nextPickPath = parentDir.rootPath;
    await configureDI(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore);

    try {
      await pumpTestApp(tester);
      await tester.pumpAndSettle();
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'SavedRestartVault', parentDir: parentDir.rootPath);

      await tester.tap(findEditorBlock());
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump(const Duration(milliseconds: 500));
      expect(findTabUnsavedIndicator('welcome'), findsOneWidget);
      await saveWithCtrlS(tester);
      final savedText = activePageText();

      await recreateApp(tester, fileSystem, settings, secureKeyStore);
      await openRecentVault(tester, 'SavedRestartVault', vaultRoot);

      expect(activePageText(), savedText);
      expect(findTabUnsavedIndicator('welcome'), findsNothing);
      expectNoPendingRecovery();
    } finally {
      await shutdownTestApp(tester);
      await parentDir.dispose();
    }
  });

  testWidgets('created page keeps its identity across rename and restart without live page files', (tester) async {
    final fileSystem = TestFileSystemService();
    final settings = InMemorySettingsService();
    final secureKeyStore = InMemorySecureKeyStore();
    final parentDir = await VaultFolderFixture.createEmpty();
    fileSystem.nextPickPath = parentDir.rootPath;
    await configureDI(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore);

    try {
      await pumpTestApp(tester);
      await tester.pumpAndSettle();
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'SessionRestartVault', parentDir: parentDir.rootPath);

      await tester.tap(findPagesPanelButton());
      await tester.pumpAndSettle();
      await tester.tap(findNewPageButton());
      await tester.pumpAndSettle();
      await tester.enterText(findPageRenameField(), 'second');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => findTabWithTitle('second').evaluate().isNotEmpty, what: 'new page tab');

      await tester.tap(findEditorBlock());
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.pump(const Duration(milliseconds: 500));
      await saveWithCtrlS(tester, pageTitle: 'second');
      final savedText = activePageText();
      final pageId = GetIt.instance<PageSystem>().activePageId.value!;

      await tester.tap(findPagesPanelButton());
      await tester.pumpAndSettle();
      final secondPage = findPageInPanel('second');
      await tester.tap(secondPage);
      await tester.pumpAndSettle();
      await tester.tap(secondPage);
      await tester.pumpAndSettle();
      await tester.enterText(findPageRenameField(), 'renamed');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => findTabWithTitle('renamed').evaluate().isNotEmpty, what: 'renamed page tab');

      await recreateApp(tester, fileSystem, settings, secureKeyStore);
      await openRecentVault(tester, 'SessionRestartVault', vaultRoot);
      await pumpUntil(tester, () => GetIt.instance<PageSystem>().activePageId.value == pageId, what: 'session restored by page ID');

      expect(findTabWithTitle('welcome'), findsOneWidget);
      expect(findTabWithTitle('renamed'), findsOneWidget);
      expect(activePageText(), savedText);
      expect(Directory(p.join(vaultRoot, 'pages')).existsSync(), isFalse);
      expectNoPendingRecovery();
    } finally {
      await shutdownTestApp(tester);
      await parentDir.dispose();
    }
  });
}
