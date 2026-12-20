// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/app/configure_di.dart';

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

  for (final graceful in [true, false]) {
    testWidgets('unsaved branch survives ${graceful ? 'recreation' : 'abrupt restart'}, then saves cleanly', (tester) async {
      final fileSystem = TestFileSystemService();
      final settings = InMemorySettingsService();
      final secureKeyStore = InMemorySecureKeyStore();
      final parentDir = await VaultFolderFixture.createEmpty();
      fileSystem.nextPickPath = parentDir.rootPath;
      await configureDI(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore);
      final vaultName = graceful ? 'UnsavedRestartVault' : 'UnsavedCrashVault';

      try {
        await pumpTestApp(tester);
        await tester.pumpAndSettle();
        final vaultRoot = await createVaultViaUi(tester, vaultName: vaultName, parentDir: parentDir.rootPath);

        await tester.tap(findEditorBlock());
        await tester.sendKeyEvent(LogicalKeyboardKey.keyU);
        await tester.pump(const Duration(milliseconds: 500));
        expect(findTabUnsavedIndicator('welcome'), findsOneWidget);
        final unsavedText = activePageText();

        await recreateApp(tester, fileSystem, settings, secureKeyStore, graceful: graceful);
        await openRecentVault(tester, vaultName, vaultRoot);
        await pumpUntil(tester, () => findTabUnsavedIndicator('welcome').evaluate().isNotEmpty, what: 'restored dirty welcome tab');
        expect(activePageText(), unsavedText);

        await saveWithCtrlS(tester);
        await recreateApp(tester, fileSystem, settings, secureKeyStore);
        await openRecentVault(tester, vaultName, vaultRoot);
        expect(activePageText(), unsavedText);
        expect(findTabUnsavedIndicator('welcome'), findsNothing);
        expectNoPendingRecovery();
      } finally {
        await shutdownTestApp(tester);
        await parentDir.dispose();
      }
    });
  }
}
