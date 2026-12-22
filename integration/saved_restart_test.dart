// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/vault/vault_system.dart';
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

  integrationTestWidgets('recent vaults survive restart and invalid folders never replace them', (tester, app) async {
    final vaultRoot = await createVaultViaUi(tester, vaultName: 'RecentVault', parentDir: app.parentPath);
    final notAVault = Directory(p.join(app.parentPath, 'NotAVault'))..createSync();

    await app.restartApp(tester);
    expect(find.text('Your local-first note vault'), findsOneWidget);
    expect(findRecentVaultEntry('RecentVault'), findsOneWidget);
    await openRecentVault(tester, 'RecentVault', vaultRoot);
    expect(findTabUnsavedIndicator('welcome'), findsNothing);

    await openSettingsAndWait(tester);
    await openAnotherVaultViaUi(tester);
    await openVaultViaUi(tester, app, notAVault.path, waitForOpen: false);
    await expectSnackBar(tester, 'InvalidVaultException: no valid vault found at ${notAVault.path}');
    expect(find.text('Your local-first note vault'), findsOneWidget);
    expect(GetIt.instance<VaultSystem>().recentVaults.map((vault) => vault.name), contains('RecentVault'));
    expect(GetIt.instance<VaultSystem>().recentVaults.map((vault) => vault.name), isNot(contains('NotAVault')));

    final damagedRoot = await prepareIndependentVaultCopy(sourceRoot: vaultRoot, parentPath: app.parentPath, folderName: 'DamagedVault');
    await Directory(p.join(damagedRoot, '.noetec')).delete(recursive: true);
    await openVaultViaUi(tester, app, damagedRoot, waitForOpen: false);
    await expectSnackBar(tester, 'InvalidVaultException: no valid vault found at $damagedRoot');
    expect(GetIt.instance<VaultSystem>().recentVaults.single.name, 'RecentVault');

    await app.restartApp(tester);
    await openVaultViaUi(tester, app, notAVault.path, waitForOpen: false);
    await expectSnackBar(tester, 'InvalidVaultException: no valid vault found at ${notAVault.path}');
    expect(GetIt.instance<VaultSystem>().recentVaults.single.name, 'RecentVault');
  });

  integrationTestWidgets('two vaults preserve independent content identities recent order and active sessions', (tester, app) async {
    final vaultA = await createVaultViaUi(tester, vaultName: 'VaultA', parentDir: app.parentPath);
    final pageA = await createPageViaUi(tester, 'untitled');
    await tester.tap(findEditorBlock());
    await enterTextViaIme(tester, 'alpha-secret');
    await pumpUntilBranchDurable(tester);
    await saveWithCtrlS(tester, pageTitle: 'untitled');
    await openSettingsAndWait(tester);
    final ownerA = GetIt.instance<UserDeviceController>().state.value!.operator!.userId;
    await openAnotherVaultViaUi(tester);

    final vaultB = await createVaultViaUi(tester, vaultName: 'VaultB', parentDir: app.parentPath);
    final pageB = await createPageViaUi(tester, 'untitled');
    await tester.tap(findEditorBlock());
    await enterTextViaIme(tester, 'beta-secret');
    await pumpUntilBranchDurable(tester);
    await saveWithCtrlS(tester, pageTitle: 'untitled');
    expect(activePageText(), isNot(contains('alpha-secret')));
    expect(GetIt.instance<PageSystem>().openPages.containsKey(pageA), isFalse);
    await openSettingsAndWait(tester);
    final ownerB = GetIt.instance<UserDeviceController>().state.value!.operator!.userId;
    expect(ownerB, isNot(ownerA));
    await openAnotherVaultViaUi(tester);
    expect(GetIt.instance<VaultSystem>().recentVaults.map((vault) => vault.name).take(2), ['VaultB', 'VaultA']);

    await openRecentVault(tester, 'VaultA', vaultA);
    expect(GetIt.instance<PageSystem>().activePageId.value, pageA);
    expect(activePageText(), contains('alpha-secret'));
    expect(activePageText(), isNot(contains('beta-secret')));
    await openPageViaUi(tester, 'welcome');
    await openPageByIdViaUi(tester, pageA);
    await openSettingsAndWait(tester);
    await openAnotherVaultViaUi(tester);
    await openRecentVault(tester, 'VaultB', vaultB);
    expect(GetIt.instance<PageSystem>().activePageId.value, pageB);
    expect(activePageText(), contains('beta-secret'));
    expect(activePageText(), isNot(contains('alpha-secret')));

    await app.restartApp(tester);
    expect(GetIt.instance<VaultSystem>().recentVaults.map((vault) => vault.name).take(2), ['VaultB', 'VaultA']);
    await openRecentVault(tester, 'VaultA', vaultA);
    expect(GetIt.instance<PageSystem>().activePageId.value, pageA);
    expect(findTabWithTitle('welcome'), findsOneWidget);
    expect(findTabWithTitle('untitled'), findsOneWidget);
    await openSettingsAndWait(tester);
    await openAnotherVaultViaUi(tester);
    expect(GetIt.instance<VaultSystem>().recentVaults.map((vault) => vault.name).take(2), ['VaultA', 'VaultB']);
  });

  integrationTestWidgets('switching vaults while a remote edit is undelivered keeps it isolated until synchronization', (tester, owner) async {
    final participant = await IntegrationTestHarness.createUnconfigured();
    addTearDown(participant.parentDir.dispose);
    final sharedRoot = await createVaultViaUi(tester, vaultName: 'PendingSyncVault', parentDir: owner.parentPath);
    await openSettingsAndWait(tester);
    final invitation = await createInvitationViaUi(tester, 'Alice');
    final participantRoot = await prepareIndependentVaultCopy(sourceRoot: sharedRoot, parentPath: participant.parentPath, folderName: 'PendingSyncVault');

    await switchToProfile(tester, participant);
    await openVaultViaUi(tester, participant, participantRoot, waitForStorage: false);
    await openSettingsAndWait(tester);
    final joinRequest = await joinViaInvitationViaUi(tester, payload: invitation, participantName: 'Alice');
    await switchToProfile(tester, owner);
    await openRecentVault(tester, 'PendingSyncVault', sharedRoot);
    await openSettingsAndWait(tester);
    await confirmJoinRequestViaUi(tester, participantName: 'Alice', request: joinRequest);
    await openAnotherVaultViaUi(tester);
    final localRoot = await createVaultViaUi(tester, vaultName: 'LocalVault', parentDir: owner.parentPath);

    await switchToProfile(tester, participant);
    await openRecentVault(tester, 'PendingSyncVault', participantRoot);
    await deliverSyncArea(tester, sourceRoot: sharedRoot, targetRoot: participantRoot);
    await tester.tap(findEditorBlock());
    await enterTextViaIme(tester, 'late-edit');
    await pumpUntilBranchDurable(tester);
    await saveWithCtrlS(tester);

    await switchToProfile(tester, owner);
    await openRecentVault(tester, 'LocalVault', localRoot);
    expect(activePageText(), isNot(contains('late-edit')));
    await openSettingsAndWait(tester);
    await openAnotherVaultViaUi(tester);
    await openRecentVault(tester, 'PendingSyncVault', sharedRoot);
    expect(activePageText(), isNot(contains('late-edit')));
    await openSettingsAndWait(tester);
    await openAnotherVaultViaUi(tester);
    await openRecentVault(tester, 'LocalVault', localRoot);
    await createPageViaUi(tester, 'local-only');
    await tester.tap(findEditorBlock());
    await enterTextViaIme(tester, 'local-content');
    await pumpUntilBranchDurable(tester);
    await saveWithCtrlS(tester, pageTitle: 'local-only');

    await openSettingsAndWait(tester);
    await openAnotherVaultViaUi(tester);
    await openRecentVault(tester, 'PendingSyncVault', sharedRoot);
    await deliverSyncArea(tester, sourceRoot: participantRoot, targetRoot: sharedRoot);
    await openPageViaUi(tester, 'welcome');
    expect(activePageText(), contains('late-edit'));
    expect(activePageText(), isNot(contains('local-content')));
  });
}
