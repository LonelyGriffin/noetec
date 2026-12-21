// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:path/path.dart' as p;

import 'helpers/app_restart.dart';
import 'helpers/ime_text_input.dart';
import 'helpers/integration_test_harness.dart';
import 'helpers/pump_until.dart';
import 'helpers/vault_flows.dart';
import 'helpers/widget_finders.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  integrationTestWidgets('saved text survives full application recreation without recovery', (tester, app) async {
    final vaultRoot = await createVaultViaUi(tester, vaultName: 'SavedRestartVault', parentDir: app.parentPath);

    await tester.tap(findEditorBlock());
    await enterTextViaIme(tester, 'h');
    await pumpUntilBranchDurable(tester);
    expect(findTabUnsavedIndicator('welcome'), findsOneWidget);
    await saveWithCtrlS(tester);
    final savedText = activePageText();

    await app.restartApp(tester);
    await openRecentVault(tester, 'SavedRestartVault', vaultRoot);

    expect(activePageText(), savedText);
    expect(findTabUnsavedIndicator('welcome'), findsNothing);
    expectNoPendingRecovery();
  });

  integrationTestWidgets('created page keeps its identity across rename and restart without live page files', (tester, app) async {
    final vaultRoot = await createVaultViaUi(tester, vaultName: 'SessionRestartVault', parentDir: app.parentPath);

    await tester.tap(findPagesPanelButton());
    await tester.pumpAndSettle();
    await tester.tap(findNewPageButton());
    await tester.pumpAndSettle();
    await tester.enterText(findPageRenameField(), 'second');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpUntil(tester, () => findTabWithTitle('second').evaluate().isNotEmpty, what: 'new page tab');

    await tester.tap(findEditorBlock());
    await enterTextViaIme(tester, 's');
    await pumpUntilBranchDurable(tester);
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

    await app.restartApp(tester);
    await openRecentVault(tester, 'SessionRestartVault', vaultRoot);
    await pumpUntil(tester, () => GetIt.instance<PageSystem>().activePageId.value == pageId, what: 'session restored by page ID');

    expect(findTabWithTitle('welcome'), findsOneWidget);
    expect(findTabWithTitle('renamed'), findsOneWidget);
    expect(activePageText(), savedText);
    expect(Directory(p.join(vaultRoot, 'pages')).existsSync(), isFalse);
    expectNoPendingRecovery();
  });
}
