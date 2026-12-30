// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

import 'helpers/app_restart.dart';
import 'helpers/ime_text_input.dart';
import 'helpers/integration_test_harness.dart';
import 'helpers/pump_until.dart';
import 'helpers/vault_flows.dart';
import 'helpers/widget_finders.dart';

/// User-facing identity and device behavior that is independent of the storage
/// format. The normative target is `openspec/reference/sync-security-v3.md`.
String mutatePayloadField(String payload, String field) {
  final json = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(payload)))) as Map<String, dynamic>;
  final value = json[field] as String;
  final replacement = value.startsWith('A') ? 'B' : 'A';
  json[field] = '$replacement${value.substring(1)}';
  return base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const viewSize = Size(1280, 800);

  group('user & device management', () {
    integrationTestWidgets('fresh vault establishes owner identity and bootstrap registries', (tester, app) async {
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'OwnerVault', parentDir: app.parentPath);
      await openSettingsAndWait(tester);

      expect(find.text('Become the owner'), findsNothing, reason: 'vault creation establishes the owner');
      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('owner'), findsWidgets, reason: 'owner badge');
      expect(find.text('Default Device'), findsWidgets, reason: 'initial registered device');
      expect(find.text('No user registry yet'), findsNothing);
      expect(find.text('No device registry yet'), findsNothing);
      expect(find.text('Your identity'), findsNothing);

      final snapshot = currentUserDeviceSnapshot();
      final ownerId = snapshot.operator!.userId;
      final deviceId = snapshot.device!.uuid;
      for (final relativePath in [
        p.join('.noetec', 'vault.json'),
        p.join('.noetec', 'device.json'),
        p.join('.noetec', 'state.sqlite'),
        p.join('.noetec', 'cache', 'index.sqlite'),
        p.join('.noetec', 'session.json'),
        p.join('.sync', 'users.json'),
        p.join('.sync', 'devices', '$ownerId.json'),
      ]) {
        expect(File(p.join(vaultRoot, relativePath)).existsSync(), isTrue, reason: relativePath);
      }
      expect(Directory(p.join(vaultRoot, '.sync', 'streams', '$ownerId--$deviceId')).existsSync(), isTrue);
      expect(Directory(p.join(vaultRoot, 'pages')).existsSync(), isFalse);

      await openAnotherVaultViaUi(tester);
      expect(GetIt.instance<VaultSystem>().recentVaults.first.name, 'OwnerVault');
    }, viewSize: viewSize);

    integrationTestWidgets('vault creation rejects empty and occupied names without changing recent vaults', (tester, app) async {
      final takenDirectory = Directory(p.join(app.parentPath, 'TakenName'));
      await takenDirectory.create();
      final vaultSystem = GetIt.instance<VaultSystem>();

      for (final invalidName in ['', '   ']) {
        await tester.tap(findCreateVaultButton());
        await tester.pumpAndSettle();
        await tester.enterText(findVaultNameField(), invalidName);
        await tester.tap(findDialogCreateButton());
        await tester.pumpAndSettle();
        expect(find.text('Your local-first note vault'), findsOneWidget);
        expect(vaultSystem.recentVaults, isEmpty);
        expect(Directory(app.parentPath).listSync().whereType<Directory>(), hasLength(1));
      }

      await tester.tap(findCreateVaultButton());
      await tester.pumpAndSettle();
      await tester.enterText(findVaultNameField(), 'TakenName');
      await tester.tap(findDialogCreateButton());
      await expectSnackBar(tester, 'DirectoryAlreadyExistsException: directory already exists at ${takenDirectory.path}');
      expect(vaultSystem.currentVault.value, isNull);
      expect(vaultSystem.recentVaults, isEmpty);
      expect(takenDirectory.listSync(), isEmpty);

      await tester.tap(findCreateVaultButton());
      await tester.pumpAndSettle();
      await tester.enterText(findVaultNameField(), 'CancelledVault');
      await tester.tap(findDialogCancelButton());
      await tester.pumpAndSettle();
      expect(Directory(p.join(app.parentPath, 'CancelledVault')).existsSync(), isFalse);
      expect(vaultSystem.recentVaults, isEmpty);
    }, viewSize: viewSize);

    integrationTestWidgets('the recovery seed is stable and a valid device name survives restart', (tester, app) async {
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'OnboardVault', parentDir: app.parentPath);
      await openSettingsAndWait(tester);

      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('Default Device'), findsWidgets);
      expect(find.text('Recovery seed'), findsNothing);
      final seed = await showRecoverySeedViaUi(tester);
      expect(seed.trim().split(RegExp(r'\s+')), hasLength(24));
      expect(await showRecoverySeedViaUi(tester), seed);

      await tester.tap(find.byTooltip('Rename device'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(findDialogTextField('Device name')).controller!.text, 'Default Device');
      await tester.enterText(findDialogTextField('Device name'), '');
      await tester.pump();
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Rename')).onPressed, isNull);
      expect(find.text('Rename device'), findsOneWidget);
      await tester.enterText(findDialogTextField('Device name'), 'My Laptop');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
      await pumpUntil(tester, () => find.text('My Laptop').evaluate().isNotEmpty, what: 'renamed device name');

      await app.restartApp(tester);
      await openRecentVault(tester, 'OnboardVault', vaultRoot);
      await openSettingsAndWait(tester);
      expect(find.text('My Laptop'), findsWidgets, reason: 'device rename survives recreating the app');
      await tester.tap(find.byTooltip('Rename device'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(findDialogTextField('Device name')).controller!.text, 'My Laptop');
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
    }, viewSize: viewSize);

    integrationTestWidgets('invalid foreign and unverifiable recovery seeds leave identity and registries untouched', (tester, owner) async {
      final participant = await IntegrationTestHarness.createUnconfigured();
      addTearDown(participant.parentDir.dispose);
      final ownerRoot = await createVaultViaUi(tester, vaultName: 'SeedSourceVault', parentDir: owner.parentPath);
      await openSettingsAndWait(tester);
      final ownerSeed = await showRecoverySeedViaUi(tester);
      final participantRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: participant.parentPath, folderName: 'SeedTargetVault');

      await switchToProfile(tester, participant);
      await openVaultViaUi(tester, participant, participantRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      await restoreSeedViaUi(tester, 'alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu');
      expect(find.text('Enter the 24-word recovery seed'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(currentUserDeviceSnapshot().operator, isNull);

      await tester.enterText(findDialogTextField('Recovery seed (24 words)'), List.filled(24, 'zzzz').join(' '));
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await expectSnackBar(tester, 'Invalid recovery seed or this seed does not belong to the vault.');
      expect(find.text('Your identity'), findsOneWidget);
      expect(currentUserDeviceSnapshot().operator, isNull);

      await tester.tap(find.text('Restore from recovery seed'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(findDialogTextField('Recovery seed (24 words)')).controller!.text, isEmpty);
      expect(find.text('Enter the 24-word recovery seed'), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();

      final missingUsersRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: participant.parentPath, folderName: 'MissingUsersVault');
      await File(p.join(missingUsersRoot, '.sync', 'users.json')).delete();
      await openAnotherVaultViaUi(tester);
      await openVaultViaUi(tester, participant, missingUsersRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      await restoreSeedViaUi(tester, ownerSeed);
      await expectSnackBar(tester, 'This vault has no registered users.');
      expect(currentUserDeviceSnapshot().operator, isNull);

      await switchToProfile(tester, owner);
      final foreignOwnerRoot = await createVaultViaUi(tester, vaultName: 'ForeignOwnerVault', parentDir: owner.parentPath);
      final foreignParticipantRoot = await prepareIndependentVaultCopy(sourceRoot: foreignOwnerRoot, parentPath: participant.parentPath, folderName: 'ForeignTargetVault');
      final foreignRegistry = File(p.join(foreignParticipantRoot, '.sync', 'users.json'));
      final registryBefore = await foreignRegistry.readAsString();
      await switchToProfile(tester, participant);
      await openVaultViaUi(tester, participant, foreignParticipantRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      await restoreSeedViaUi(tester, ownerSeed);
      await expectSnackBar(tester, 'This seed does not belong to the vault.');
      expect(currentUserDeviceSnapshot().operator, isNull);
      expect(await foreignRegistry.readAsString(), registryBefore);
    }, viewSize: viewSize);

    integrationTestWidgets('revoking the device does not revoke the owner user or their key', (tester, app) async {
      await createVaultViaUi(tester, vaultName: 'RevokeVault', parentDir: app.parentPath);
      await openSettingsAndWait(tester);

      await tester.tap(find.byTooltip('Revoke device'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Revoke'));
      await pumpUntil(tester, () => find.text('Revoked').evaluate().isNotEmpty, what: 'revoked device state');

      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('owner'), findsWidgets, reason: 'owner badge survives device revocation');
      expect(find.text('Revoked'), findsOneWidget, reason: 'device revocation is a visible tombstone, not user removal');

      await tester.tap(find.widgetWithText(OutlinedButton, 'Show recovery seed'));
      await tester.pumpAndSettle();
      expect(find.text('Recovery seed'), findsOneWidget, reason: 'user key recovery remains available');
      await tester.tap(find.widgetWithText(TextButton, 'Close'));
      await tester.pumpAndSettle();
    }, viewSize: viewSize);

    integrationTestWidgets('malformed tampered and foreign invitations fail closed and allow a valid retry', (tester, owner) async {
      final participant = await IntegrationTestHarness.createUnconfigured();
      addTearDown(participant.parentDir.dispose);
      final ownerRoot = await createVaultViaUi(tester, vaultName: 'InvitationSourceVault', parentDir: owner.parentPath);
      await openSettingsAndWait(tester);
      final invitation = await createInvitationViaUi(tester, 'Alice');
      final participantRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: participant.parentPath, folderName: 'InvitationTargetVault');

      await switchToProfile(tester, participant);
      await openVaultViaUi(tester, participant, participantRoot, waitForStorage: false);
      await openSettingsAndWait(tester);

      Future<void> rejectInvitation(String payload, String message) async {
        await tester.tap(find.text('Join via invitation'));
        await tester.pumpAndSettle();
        await tester.enterText(findDialogTextField('Invitation'), payload);
        await tester.enterText(findDialogTextField('Your name'), 'Alice');
        await tester.tap(find.widgetWithText(FilledButton, 'Join'));
        await expectSnackBar(tester, message);
        expect(currentUserDeviceSnapshot().operator, isNull);
        expect(find.text('Your identity'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
        await tester.pumpAndSettle();
      }

      await rejectInvitation('hello world, not an invitation', 'Invalid input.');
      await rejectInvitation(mutatePayloadField(invitation, 'sig'), 'This invitation is invalid or was tampered with.');
      final validRequest = await joinViaInvitationViaUi(tester, payload: invitation, participantName: 'Alice');
      expect(validRequest, isNotEmpty);
      expect(currentUserDeviceSnapshot().operator, isNotNull);

      await switchToProfile(tester, owner);
      final otherOwnerRoot = await createVaultViaUi(tester, vaultName: 'OtherInvitationVault', parentDir: owner.parentPath);
      final otherParticipantRoot = await prepareIndependentVaultCopy(sourceRoot: otherOwnerRoot, parentPath: participant.parentPath, folderName: 'OtherInvitationTargetVault');
      await switchToProfile(tester, participant);
      await openVaultViaUi(tester, participant, otherParticipantRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      await rejectInvitation(invitation, 'This invitation belongs to a different vault.');
    }, viewSize: viewSize);

    integrationTestWidgets('cancelled invitations and forged join requests cannot authorize a participant', (tester, owner) async {
      final bob = await IntegrationTestHarness.createUnconfigured();
      final dave = await IntegrationTestHarness.createUnconfigured();
      addTearDown(bob.parentDir.dispose);
      addTearDown(dave.parentDir.dispose);
      final ownerRoot = await createVaultViaUi(tester, vaultName: 'InvitationValidationVault', parentDir: owner.parentPath);
      await openSettingsAndWait(tester);

      final bobInvitation = await createInvitationViaUi(tester, 'Bob');
      await cancelInvitationViaUi(tester, 'Bob', confirm: false);
      expect(find.text('Bob (invited)'), findsOneWidget);
      await cancelInvitationViaUi(tester, 'Bob');
      expect(find.text('Bob (invited)'), findsNothing);
      final bobRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: bob.parentPath, folderName: 'BobVault');
      await switchToProfile(tester, bob);
      await openVaultViaUi(tester, bob, bobRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      final bobRequest = await joinViaInvitationViaUi(tester, payload: bobInvitation, participantName: 'Bob');

      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'InvitationValidationVault', ownerRoot);
      await openSettingsAndWait(tester);
      await createInvitationViaUi(tester, 'Carol');
      await confirmJoinRequestViaUi(tester, participantName: 'Carol', request: bobRequest);
      await expectSnackBar(tester, 'This invitation was already used or cancelled.');
      expect(find.text('Carol (invited)'), findsOneWidget);
      expect(currentUserDeviceSnapshot().users!.users.any((user) => user.name == 'Bob'), isFalse);

      final daveInvitation = await createInvitationViaUi(tester, 'Dave');
      final daveRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: dave.parentPath, folderName: 'DaveVault');
      await switchToProfile(tester, dave);
      await openVaultViaUi(tester, dave, daveRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      final daveRequest = await joinViaInvitationViaUi(tester, payload: daveInvitation, participantName: 'Dave');

      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'InvitationValidationVault', ownerRoot);
      await openSettingsAndWait(tester);
      await confirmJoinRequestViaUi(tester, participantName: 'Dave', request: daveInvitation);
      await expectSnackBar(tester, 'The join request is malformed.');
      expect(find.text('Dave (invited)'), findsOneWidget);
      await confirmJoinRequestViaUi(tester, participantName: 'Dave', request: mutatePayloadField(daveRequest, 'sec'));
      await expectSnackBar(tester, 'The join request does not match the invitation.');
      expect(find.text('Dave (invited)'), findsOneWidget);
      await confirmJoinRequestViaUi(tester, participantName: 'Dave', request: mutatePayloadField(daveRequest, 'name'));
      await expectSnackBar(tester, 'The join request failed the key check.');
      expect(find.text('Dave (invited)'), findsOneWidget);
      await confirmJoinRequestViaUi(tester, participantName: 'Dave', request: daveRequest);
      await pumpUntil(tester, () => currentUserDeviceSnapshot().users?.users.any((user) => user.name == 'Dave') ?? false, what: 'valid join request to be accepted');
      expect(find.text('Dave (invited)'), findsNothing);
    }, viewSize: viewSize);

    integrationTestWidgets('an invited participant writes after confirmation and the owner receives the page', (tester, owner) async {
      final participant = await IntegrationTestHarness.createUnconfigured();
      addTearDown(participant.parentDir.dispose);
      final ownerRoot = await createVaultViaUi(tester, vaultName: 'SharedVault', parentDir: owner.parentPath);
      await openSettingsAndWait(tester);
      final invitation = await createInvitationViaUi(tester, 'Alice');
      final participantRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: participant.parentPath, folderName: 'SharedVault');

      await switchToProfile(tester, participant);
      await openVaultViaUi(tester, participant, participantRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      expect(find.text('Your identity'), findsOneWidget);
      final joinRequest = await joinViaInvitationViaUi(tester, payload: invitation, participantName: 'Alice');
      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('Alice'), findsNothing);

      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'SharedVault', ownerRoot);
      await openSettingsAndWait(tester);
      await confirmJoinRequestViaUi(tester, participantName: 'Alice', request: joinRequest);
      await pumpUntil(tester, () => currentUserDeviceSnapshot().users?.users.any((user) => user.name == 'Alice') ?? false, what: 'Alice to become active');
      final aliceId = currentUserDeviceSnapshot().users!.users.firstWhere((user) => user.name == 'Alice').userId;

      await switchToProfile(tester, participant);
      await openRecentVault(tester, 'SharedVault', participantRoot);
      await deliverSyncArea(tester, sourceRoot: ownerRoot, targetRoot: participantRoot);
      await GetIt.instance<UserDeviceController>().refreshCommand.runAsync();
      await tester.pumpAndSettle();
      await openSettingsAndWait(tester);
      expect(find.text('Alice'), findsOneWidget);
      expect(currentUserDeviceSnapshot().users!.users.firstWhere((user) => user.name == 'Alice').userId, aliceId);

      await createPageViaUi(tester, 'alice-page');
      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, 'alice-edit');
      await pumpUntilBranchDurable(tester);
      await saveWithCtrlS(tester, pageTitle: 'alice-page');

      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'SharedVault', ownerRoot);
      await deliverSyncArea(tester, sourceRoot: participantRoot, targetRoot: ownerRoot);
      await openPageViaUi(tester, 'alice-page');
      expect(activePageText(), contains('alice-edit'));
      expectNoPendingRecovery();
    }, viewSize: viewSize);

    integrationTestWidgets('device and user revocation preserve accepted history and reject later writes and recovery', (tester, owner) async {
      final participant = await IntegrationTestHarness.createUnconfigured();
      final restoredProfile = await IntegrationTestHarness.createUnconfigured();
      addTearDown(participant.parentDir.dispose);
      addTearDown(restoredProfile.parentDir.dispose);
      final ownerRoot = await createVaultViaUi(tester, vaultName: 'RevocationVault', parentDir: owner.parentPath);
      await openSettingsAndWait(tester);
      final invitation = await createInvitationViaUi(tester, 'Alice');
      final participantRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: participant.parentPath, folderName: 'RevocationVault');

      await switchToProfile(tester, participant);
      await openVaultViaUi(tester, participant, participantRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      final joinRequest = await joinViaInvitationViaUi(tester, payload: invitation, participantName: 'Alice');
      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'RevocationVault', ownerRoot);
      await openSettingsAndWait(tester);
      await confirmJoinRequestViaUi(tester, participantName: 'Alice', request: joinRequest);
      await pumpUntil(tester, () => currentUserDeviceSnapshot().users?.users.any((user) => user.name == 'Alice') ?? false, what: 'Alice to become active');

      await switchToProfile(tester, participant);
      await openRecentVault(tester, 'RevocationVault', participantRoot);
      await deliverSyncArea(tester, sourceRoot: ownerRoot, targetRoot: participantRoot);
      await createPageViaUi(tester, 'alice-page');
      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, 'alice-edit');
      await pumpUntilBranchDurable(tester);
      await saveWithCtrlS(tester, pageTitle: 'alice-page');
      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'RevocationVault', ownerRoot);
      await deliverSyncArea(tester, sourceRoot: participantRoot, targetRoot: ownerRoot);
      await openPageViaUi(tester, 'alice-page');
      expect(activePageText(), contains('alice-edit'));

      await switchToProfile(tester, participant);
      await openRecentVault(tester, 'RevocationVault', participantRoot);
      await deliverSyncArea(tester, sourceRoot: ownerRoot, targetRoot: participantRoot);
      await GetIt.instance<UserDeviceController>().refreshCommand.runAsync();
      await tester.pumpAndSettle();
      await openSettingsAndWait(tester);
      expect(find.byTooltip('Add user'), findsNothing);
      expect(find.byTooltip('Revoke user'), findsNothing);
      expect(find.byTooltip('Rename device'), findsOneWidget);
      expect(find.byTooltip('Revoke device'), findsOneWidget);
      final participantSnapshot = currentUserDeviceSnapshot();
      final aliceId = participantSnapshot.operator!.userId;
      final aliceDeviceId = participantSnapshot.device!.uuid;
      final ownerKey = participantSnapshot.users!.users.firstWhere((user) => user.name == 'Owner').publicKey;
      await tester.tap(find.descendant(of: findUserCard('Owner'), matching: find.byTooltip('Show key')));
      await tester.pumpAndSettle();
      expect(find.descendant(of: findUserCard('Owner'), matching: find.text(ownerKey)), findsOneWidget);
      await tester.tap(find.descendant(of: findUserCard('Owner'), matching: find.byTooltip('Hide key')));
      await tester.pumpAndSettle();
      expect(find.descendant(of: findUserCard('Owner'), matching: find.text(ownerKey)), findsNothing);
      final aliceSeed = await showRecoverySeedViaUi(tester);

      await tester.tap(find.byTooltip('Revoke device'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Revoke device'), findsOneWidget);
      await tester.tap(find.byTooltip('Revoke device'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Revoke'));
      await pumpUntil(tester, () => find.text('Revoked').evaluate().isNotEmpty, what: 'participant device tombstone');
      expect(currentUserDeviceSnapshot().operator?.userId, aliceId);
      expect(currentUserDeviceSnapshot().users!.users.firstWhere((user) => user.userId == aliceId).isRemoved, isFalse);

      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'RevocationVault', ownerRoot);
      await deliverSyncArea(tester, sourceRoot: participantRoot, targetRoot: ownerRoot);
      await openPageViaUi(tester, 'welcome');
      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, 'owner-still-writes');
      await pumpUntilBranchDurable(tester);
      await saveWithCtrlS(tester);

      await switchToProfile(tester, participant);
      await openRecentVault(tester, 'RevocationVault', participantRoot);
      await deliverSyncArea(tester, sourceRoot: ownerRoot, targetRoot: participantRoot);
      await openPageViaUi(tester, 'welcome');
      expect(activePageText(), contains('owner-still-writes'));
      await openPageViaUi(tester, 'alice-page');
      expect(activePageText(), contains('alice-edit'));
      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, 'post-revoke-edit');
      await pumpUntilBranchDurable(tester);
      await saveWithCtrlS(tester, pageTitle: 'alice-page');

      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'RevocationVault', ownerRoot);
      await deliverSyncArea(tester, sourceRoot: participantRoot, targetRoot: ownerRoot);
      await openPageViaUi(tester, 'alice-page');
      expect(activePageText(), contains('alice-edit'));
      expect(activePageText(), isNot(contains('post-revoke-edit')));
      expect(GetIt.instance<VaultRuntimeAdapter>().lastFailures.value.join('\n'), contains(aliceDeviceId));

      await openSettingsAndWait(tester);
      await revokeUserViaUi(tester, 'Alice', confirm: false);
      expect(currentUserDeviceSnapshot().users!.users.firstWhere((user) => user.userId == aliceId).isRemoved, isFalse);
      await revokeUserViaUi(tester, 'Alice');
      await pumpUntil(tester, () => currentUserDeviceSnapshot().users!.users.firstWhere((user) => user.userId == aliceId).isRemoved, what: 'Alice user tombstone');
      await revokeUserViaUi(tester, 'Owner');
      await expectSnackBar(tester, 'The owner cannot be revoked.');
      expect(currentUserDeviceSnapshot().users!.users.firstWhere((user) => user.name == 'Owner').isRemoved, isFalse);
      await openPageViaUi(tester, 'welcome');
      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, 'owner-works');
      await pumpUntilBranchDurable(tester);
      await saveWithCtrlS(tester);

      await switchToProfile(tester, participant);
      await openRecentVault(tester, 'RevocationVault', participantRoot);
      await deliverSyncArea(tester, sourceRoot: ownerRoot, targetRoot: participantRoot);
      await GetIt.instance<UserDeviceController>().refreshCommand.runAsync();
      await tester.pumpAndSettle();
      expect(currentUserDeviceSnapshot().users!.users.firstWhere((user) => user.userId == aliceId).isRemoved, isTrue);
      await openPageViaUi(tester, 'welcome');
      expect(activePageText(), contains('owner-works'));
      await tester.tap(findEditorBlock());
      await enterTextViaIme(tester, 'alice-after-revoke');
      await pumpUntilBranchDurable(tester);
      await saveWithCtrlS(tester);
      await openPageViaUi(tester, 'alice-page');
      expect(activePageText(), contains('alice-edit'));

      await switchToProfile(tester, owner);
      await openRecentVault(tester, 'RevocationVault', ownerRoot);
      await deliverSyncArea(tester, sourceRoot: participantRoot, targetRoot: ownerRoot);
      await openPageViaUi(tester, 'welcome');
      expect(activePageText(), contains('owner-works'));
      expect(activePageText(), isNot(contains('alice-after-revoke')));
      expect(GetIt.instance<VaultRuntimeAdapter>().lastFailures.value.join('\n'), contains('not authorized'));
      await openPageViaUi(tester, 'alice-page');
      expect(activePageText(), contains('alice-edit'));

      final restoredRoot = await prepareIndependentVaultCopy(sourceRoot: ownerRoot, parentPath: restoredProfile.parentPath, folderName: 'RevokedRestoreVault');
      final restoredRegistry = File(p.join(restoredRoot, '.sync', 'users.json'));
      final registryBefore = await restoredRegistry.readAsString();
      await switchToProfile(tester, restoredProfile);
      await openVaultViaUi(tester, restoredProfile, restoredRoot, waitForStorage: false);
      await openSettingsAndWait(tester);
      await restoreSeedViaUi(tester, aliceSeed);
      await expectSnackBar(tester, 'This seed does not belong to the vault.');
      expect(currentUserDeviceSnapshot().operator, isNull);
      expect(await restoredRegistry.readAsString(), registryBefore);
    }, viewSize: viewSize);
  });
}
