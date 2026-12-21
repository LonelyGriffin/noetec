// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'helpers/app_restart.dart';
import 'helpers/ime_text_input.dart';
import 'helpers/integration_test_harness.dart';
import 'helpers/pump_until.dart';
import 'helpers/vault_flows.dart';
import 'helpers/widget_finders.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final graceful in [true, false]) {
    integrationTestWidgets('unsaved branch survives ${graceful ? 'recreation' : 'abrupt restart'}, then saves cleanly', (tester, app) async {
      final vaultName = graceful ? 'UnsavedRestartVault' : 'UnsavedCrashVault';
      final vaultRoot = await createVaultViaUi(tester, vaultName: vaultName, parentDir: app.parentPath);

      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, 'u');
      await pumpUntilBranchDurable(tester);
      expect(findTabUnsavedIndicator('welcome'), findsOneWidget);
      final unsavedText = activePageText();

      await app.restartApp(tester, graceful: graceful);
      await openRecentVault(tester, vaultName, vaultRoot);
      await pumpUntil(tester, () => findTabUnsavedIndicator('welcome').evaluate().isNotEmpty, what: 'restored dirty welcome tab');
      expect(activePageText(), unsavedText);

      final restoredWal = currentBranchRecord();
      expect(restoredWal, isNotNull);
      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, '2');
      await pumpUntilBranchDurable(tester, previousRecord: restoredWal);
      final editedText = activePageText();
      expect(editedText, isNot(unsavedText));

      await saveWithCtrlS(tester);
      await app.restartApp(tester);
      await openRecentVault(tester, vaultName, vaultRoot);
      expect(activePageText(), editedText);
      expect(findTabUnsavedIndicator('welcome'), findsNothing);
      expectNoPendingRecovery();
    });
  }
}
