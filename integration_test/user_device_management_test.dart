// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'helpers/integration_test_harness.dart';
import 'helpers/pump_until.dart';
import 'helpers/vault_flows.dart';
import 'helpers/widget_finders.dart';

/// User-facing identity and device behavior that is independent of the storage
/// format. The normative target is `docs/contracts/sync-security-v3.md`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const viewSize = Size(1280, 800);

  Future<void> openSettingsAndWait(WidgetTester tester) async {
    await tester.tap(findSettingsPanelButton());
    await pumpUntil(tester, () => find.text('Users').evaluate().isNotEmpty && find.text('Devices').evaluate().isNotEmpty, what: 'settings panel to populate');
  }

  group('user & device management', () {
    integrationTestWidgets('fresh vault establishes owner identity and bootstrap registries', (tester, app) async {
      await createVaultViaUi(tester, vaultName: 'OwnerVault', parentDir: app.parentPath);
      await openSettingsAndWait(tester);

      expect(find.text('Become the owner'), findsNothing, reason: 'vault creation establishes the owner');
      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('owner'), findsWidgets, reason: 'owner badge');
      expect(find.text('Default Device'), findsWidgets, reason: 'initial registered device');
      expect(find.text('No user registry yet'), findsNothing);
      expect(find.text('No device registry yet'), findsNothing);
    }, viewSize: viewSize);

    integrationTestWidgets('on-boarded vault: rename and show seed work', (tester, app) async {
      await createVaultViaUi(tester, vaultName: 'OnboardVault', parentDir: app.parentPath);
      await openSettingsAndWait(tester);

      expect(find.text('Owner'), findsOneWidget);
      expect(find.text('Default Device'), findsWidgets);

      await tester.tap(find.widgetWithText(OutlinedButton, 'Show recovery seed'));
      await tester.pumpAndSettle();
      final seedDialog = find.byType(AlertDialog);
      expect(find.descendant(of: seedDialog, matching: find.text('Recovery seed')), findsOneWidget);
      final selectable = tester.widget<SelectableText>(find.descendant(of: seedDialog, matching: find.byType(SelectableText)));
      final words = selectable.data!.trim().split(RegExp(r'\s+'));
      expect(words.length, 24, reason: 'recovery secret is shown only on demand');
      await tester.tap(find.widgetWithText(TextButton, 'Close'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Rename device'));
      await tester.pumpAndSettle();
      await tester.enterText(findDialogTextField('Device name'), 'My Laptop');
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
  });
}
