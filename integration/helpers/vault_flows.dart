// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/systems/page_system/page_catalog_service.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

import 'app_restart.dart';
import 'integration_test_harness.dart';
import 'pump_until.dart';
import 'widget_finders.dart';

Future<String> createVaultViaUi(WidgetTester tester, {required String vaultName, required String parentDir}) async {
  final sync = GetIt.instance<VaultRuntimeAdapter>();
  sync.vaultCreatedOverride = (_) => true;
  try {
    await tester.tap(findCreateVaultButton());
    await tester.pumpAndSettle();
    await tester.enterText(findVaultNameField(), vaultName);
    await tester.tap(findDialogCreateButton());
    await pumpUntilVaultOpen(tester, expectedPath: p.join(parentDir, vaultName));
    await pumpUntil(tester, () => findTabWithTitle('welcome').evaluate().isNotEmpty, what: 'welcome tab after vault creation');
    return p.join(parentDir, vaultName);
  } finally {
    sync.vaultCreatedOverride = null;
  }
}

Future<void> openVaultViaUi(WidgetTester tester, IntegrationTestHarness app, String vaultRoot, {bool waitForStorage = true, bool waitForOpen = true}) async {
  app.fileSystem.nextPickPath = vaultRoot;
  await tester.tap(findOpenVaultButton());
  await tester.pumpAndSettle();
  if (!waitForOpen) return;
  if (waitForStorage) {
    await pumpUntilVaultOpen(tester, expectedPath: vaultRoot);
    return;
  }
  await pumpUntil(tester, () {
    final vault = GetIt.instance<VaultSystem>().currentVault.value;
    return vault != null && p.equals(vault.rootPath, vaultRoot);
  }, what: 'vault to open at $vaultRoot');
}

Future<void> switchToProfile(WidgetTester tester, IntegrationTestHarness app) async {
  await shutdownTestApp(tester);
  await app.startAppAfterShutdown(tester);
}

Future<void> openSettingsAndWait(WidgetTester tester) async {
  await tester.tap(findSettingsPanelButton());
  await pumpUntil(tester, () => find.text('Users').evaluate().isNotEmpty && find.text('Devices').evaluate().isNotEmpty, what: 'settings panel to populate');
}

Future<void> openAnotherVaultViaUi(WidgetTester tester) async {
  await tester.ensureVisible(findOpenAnotherVaultButton());
  await tester.tap(findOpenAnotherVaultButton());
  await pumpUntil(tester, () => find.text('Your local-first note vault').evaluate().isNotEmpty, what: 'welcome screen after closing the vault');
}

Future<String> createPageViaUi(WidgetTester tester, String title) async {
  if (findNewPageButton().evaluate().isEmpty) {
    await tester.tap(findPagesPanelButton());
    await tester.pumpAndSettle();
  }
  await tester.tap(findNewPageButton());
  await tester.pumpAndSettle();
  await tester.enterText(findPageRenameField(), title);
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await pumpUntil(tester, () => findTabWithTitle(title).evaluate().isNotEmpty, what: '$title page tab');
  return GetIt.instance<PageSystem>().activePageId.value!;
}

Future<String> openPageViaUi(WidgetTester tester, String title) async {
  final entry = GetIt.instance<PageCatalogService>().entries.firstWhere((entry) => entry.name == title);
  await openPageByIdViaUi(tester, entry.pageId);
  return entry.pageId;
}

Future<void> openPageByIdViaUi(WidgetTester tester, String pageId) async {
  if (find.byKey(ValueKey('page-$pageId')).evaluate().isEmpty) {
    await tester.tap(findPagesPanelButton());
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(find.byKey(ValueKey('page-$pageId')));
  await tester.tap(find.byKey(ValueKey('page-$pageId')));
  await pumpUntil(tester, () => GetIt.instance<PageSystem>().activePageId.value == pageId, what: 'page $pageId to open');
}

Future<void> beginPageRenameViaUi(WidgetTester tester, String pageId) async {
  if (find.byKey(ValueKey('page-$pageId')).evaluate().isEmpty) {
    await tester.tap(findPagesPanelButton());
    await tester.pumpAndSettle();
  }
  for (var attempt = 0; attempt < 3 && findPageRenameField().evaluate().isEmpty; attempt++) {
    await tester.ensureVisible(find.byKey(ValueKey('page-$pageId')));
    await tester.tap(find.byKey(ValueKey('page-$pageId')));
    await tester.pumpAndSettle();
  }
  expect(findPageRenameField(), findsOneWidget);
}

Future<String> createInvitationViaUi(WidgetTester tester, String participantName) async {
  await tester.ensureVisible(find.byTooltip('Add user'));
  await tester.tap(find.byTooltip('Add user'));
  await tester.pumpAndSettle();
  await tester.enterText(findDialogTextField('Name'), participantName);
  await tester.tap(find.widgetWithText(FilledButton, 'Invite user'));
  await pumpUntil(tester, () => find.text('Invitation created').evaluate().isNotEmpty, what: 'invitation reveal');
  await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
  await tester.pumpAndSettle();
  final clipboard = await Clipboard.getData(Clipboard.kTextPlain);
  final payload = clipboard?.text;
  if (payload == null || payload.isEmpty) {
    throw StateError('The invitation was not copied');
  }
  expect(find.text('Invitation copied to clipboard'), findsOneWidget);
  await tester.tap(find.widgetWithText(TextButton, 'Close'));
  await pumpUntil(tester, () => find.text('$participantName (invited)').evaluate().isNotEmpty, what: 'pending invitation row');
  return payload;
}

Future<String> joinViaInvitationViaUi(WidgetTester tester, {required String payload, required String participantName}) async {
  await tester.ensureVisible(find.text('Join via invitation'));
  await tester.tap(find.text('Join via invitation'));
  await tester.pumpAndSettle();
  await tester.enterText(findDialogTextField('Invitation'), payload);
  await tester.enterText(findDialogTextField('Your name'), participantName);
  await tester.tap(find.widgetWithText(FilledButton, 'Join'));
  await pumpUntil(tester, () => find.text('Join request').evaluate().isNotEmpty, what: 'join request reveal');
  await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
  await tester.pumpAndSettle();
  final clipboard = await Clipboard.getData(Clipboard.kTextPlain);
  final request = clipboard?.text;
  if (request == null || request.isEmpty) {
    throw StateError('The join request was not copied');
  }
  expect(find.text('Join request copied to clipboard'), findsOneWidget);
  await tester.tap(find.widgetWithText(TextButton, 'Close'));
  await tester.pumpAndSettle();
  return request;
}

Finder _invitationCard(String participantName) => find.ancestor(of: find.text('$participantName (invited)'), matching: find.byType(Card));

Future<void> confirmJoinRequestViaUi(WidgetTester tester, {required String participantName, required String request}) async {
  await tester.ensureVisible(_invitationCard(participantName));
  await tester.tap(find.descendant(of: _invitationCard(participantName), matching: find.byTooltip('Confirm join request')));
  await tester.pumpAndSettle();
  await tester.enterText(findDialogTextField('Join request'), request);
  await tester.tap(find.widgetWithText(FilledButton, 'Confirm'));
  await tester.pumpAndSettle();
}

Future<void> cancelInvitationViaUi(WidgetTester tester, String participantName, {bool confirm = true}) async {
  await tester.ensureVisible(_invitationCard(participantName));
  await tester.tap(find.descendant(of: _invitationCard(participantName), matching: find.byTooltip('Cancel invitation')));
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(confirm ? FilledButton : TextButton, confirm ? 'Cancel invitation' : 'Keep'));
  await tester.pumpAndSettle();
}

Finder findUserCard(String userName) => find.ancestor(of: find.text(userName), matching: find.byType(Card));

Future<void> revokeUserViaUi(WidgetTester tester, String userName, {bool confirm = true}) async {
  await tester.ensureVisible(findUserCard(userName));
  await tester.tap(find.descendant(of: findUserCard(userName), matching: find.byTooltip('Revoke user')));
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(confirm ? FilledButton : TextButton, confirm ? 'Revoke' : 'Cancel'));
  await tester.pumpAndSettle();
}

Future<String> showRecoverySeedViaUi(WidgetTester tester) async {
  await tester.ensureVisible(find.widgetWithText(OutlinedButton, 'Show recovery seed'));
  await tester.tap(find.widgetWithText(OutlinedButton, 'Show recovery seed'));
  await pumpUntil(tester, () => find.text('Recovery seed').evaluate().isNotEmpty, what: 'recovery seed dialog');
  final seed = tester.widget<SelectableText>(find.descendant(of: find.byType(AlertDialog), matching: find.byType(SelectableText))).data!;
  await tester.tap(find.widgetWithText(FilledButton, 'Copy'));
  await tester.pumpAndSettle();
  final clipboard = await Clipboard.getData(Clipboard.kTextPlain);
  expect(clipboard?.text, seed);
  expect(find.text('Seed copied to clipboard'), findsOneWidget);
  await tester.tap(find.widgetWithText(TextButton, 'Close'));
  await tester.pumpAndSettle();
  return seed;
}

Future<void> restoreSeedViaUi(WidgetTester tester, String seed, {String? deviceName}) async {
  await tester.ensureVisible(find.text('Restore from recovery seed'));
  await tester.tap(find.text('Restore from recovery seed'));
  await tester.pumpAndSettle();
  await tester.enterText(findDialogTextField('Recovery seed (24 words)'), seed);
  if (deviceName != null) {
    await tester.enterText(findDialogTextField('Device name (optional)'), deviceName);
  }
  await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
  await tester.pumpAndSettle();
}

Future<void> expectSnackBar(WidgetTester tester, String message) async {
  await pumpUntil(tester, () => find.text(message).evaluate().isNotEmpty, what: 'snackbar: $message');
  tester.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger)).hideCurrentSnackBar();
  await tester.pumpAndSettle();
}

Future<String> prepareIndependentVaultCopy({required String sourceRoot, required String parentPath, required String folderName}) async {
  final targetRoot = p.join(parentPath, folderName);
  final localDir = Directory(p.join(targetRoot, '.noetec'));
  await localDir.create(recursive: true);
  await copySyncArea(sourceRoot, targetRoot);
  final manifestFile = File(p.join(sourceRoot, '.noetec', 'vault.json'));
  final manifest = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
  manifest['rootPath'] = targetRoot;
  await File(p.join(localDir.path, 'vault.json')).writeAsString(jsonEncode(manifest));
  return targetRoot;
}

Future<void> copySyncArea(String sourceRoot, String targetRoot) async {
  final source = Directory(p.join(sourceRoot, '.sync'));
  if (!await source.exists()) return;
  final target = Directory(p.join(targetRoot, '.sync'));
  await target.create(recursive: true);
  for (final entity in source.listSync(recursive: true, followLinks: false)) {
    final relative = p.relative(entity.path, from: source.path);
    final destinationPath = p.join(target.path, relative);
    if (entity is Directory) {
      await Directory(destinationPath).create(recursive: true);
    } else if (entity is File) {
      await File(destinationPath).parent.create(recursive: true);
      await entity.copy(destinationPath);
    }
  }
}

Future<SyncRoundResult?> deliverSyncArea(WidgetTester tester, {required String sourceRoot, required String targetRoot}) async {
  await copySyncArea(sourceRoot, targetRoot);
  final result = await GetIt.instance<VaultRuntimeAdapter>().runSyncRound();
  await tester.pumpAndSettle();
  return result;
}

bool journalContains(String vaultRoot, Pattern pattern) {
  final streams = Directory(p.join(vaultRoot, '.sync', 'streams'));
  if (!streams.existsSync()) return false;
  for (final entity in streams.listSync(recursive: true, followLinks: false)) {
    if (entity is File && entity.path.endsWith('.jsonl') && entity.readAsStringSync().contains(pattern)) {
      return true;
    }
  }
  return false;
}

UserDeviceSnapshot currentUserDeviceSnapshot() => GetIt.instance<UserDeviceController>().state.value!;
