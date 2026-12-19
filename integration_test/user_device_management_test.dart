// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/app/configure_di.dart';

import 'helpers/in_memory_secure_key_store.dart';
import 'helpers/in_memory_settings_service.dart';
import 'helpers/pump_test_app.dart';
import 'helpers/pump_until.dart';
import 'helpers/test_file_system_service.dart';
import 'helpers/vault_flows.dart';
import 'helpers/vault_folder_fixture.dart';
import 'helpers/widget_finders.dart';

/// User-facing identity and device behavior that is independent of the storage
/// format. The normative target is `docs/contracts/sync-security-v3.md`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<void> openSettingsAndWait(WidgetTester tester) async {
    await tester.tap(findSettingsPanelButton());
    await pumpUntil(tester, () => find.text('Users').evaluate().isNotEmpty && find.text('Devices').evaluate().isNotEmpty, what: 'settings panel to populate');
  }

  group('user & device management', () {
    late TestFileSystemService fileSystem;
    late InMemorySecureKeyStore secureKeyStore;
    late VaultFolderFixture parent;

    setUp(() async {
      fileSystem = TestFileSystemService();
      secureKeyStore = InMemorySecureKeyStore();
      parent = await VaultFolderFixture.createEmpty();
      fileSystem.nextPickPath = parent.rootPath;
      await configureDI(fileSystem: fileSystem, settings: InMemorySettingsService(), secureKeyStore: secureKeyStore);
    });

    tearDown(() async {
      await GetIt.instance.reset();
      await parent.dispose();
    });

    testWidgets('fresh vault establishes owner identity and bootstrap registries', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await pumpTestApp(tester);
      await tester.pumpAndSettle();

      await createVaultViaUi(tester, vaultName: 'OwnerVault', parentDir: parent.rootPath);
      await openSettingsAndWait(tester);

      expect(find.text('Become the owner'), findsNothing, reason: 'vault creation establishes the owner');
      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('owner'), findsWidgets, reason: 'owner badge');
      expect(find.text('Default Device'), findsWidgets, reason: 'initial registered device');
      expect(find.text('No user registry yet'), findsNothing);
      expect(find.text('No device registry yet'), findsNothing);
    });

    testWidgets('on-boarded vault: rename and show seed work', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await pumpTestApp(tester);
      await tester.pumpAndSettle();

      await createVaultViaUi(tester, vaultName: 'OnboardVault', parentDir: parent.rootPath);
      await openSettingsAndWait(tester);

      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('Default Device'), findsWidgets);

      await tester.tap(find.widgetWithText(OutlinedButton, 'Show recovery seed'));
      await tester.pumpAndSettle();
      expect(find.text('Recovery seed'), findsOneWidget);
      final selectable = tester.widget<SelectableText>(find.byType(SelectableText));
      final words = selectable.data!.trim().split(RegExp(r'\s+'));
      expect(words.length, 24, reason: 'recovery secret is shown only on demand');
      await tester.tap(find.widgetWithText(TextButton, 'Close'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Rename device'));
      await tester.pumpAndSettle();
      await tester.enterText(find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)), 'My Laptop');
      await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
      await pumpUntil(tester, () => find.text('My Laptop').evaluate().isNotEmpty, what: 'renamed device name');

      await tester.tap(findSettingsPanelButton());
      await tester.pumpAndSettle();
      await tester.ensureVisible(findOpenAnotherVaultButton());
      await tester.tap(findOpenAnotherVaultButton());
      await tester.pumpAndSettle();
      await tester.tap(findRecentVaultEntry('OnboardVault'));
      await tester.pumpAndSettle();
      await openSettingsAndWait(tester);

      expect(find.text('My Laptop'), findsWidgets, reason: 'device rename survives closing and reopening the vault');
    });

    testWidgets('revoking the device does not revoke the owner user or their key', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await pumpTestApp(tester);
      await tester.pumpAndSettle();

      await createVaultViaUi(tester, vaultName: 'RevokeVault', parentDir: parent.rootPath);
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
    });
  });
}
