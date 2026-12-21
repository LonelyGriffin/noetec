// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'helpers/ime_text_input.dart';
import 'helpers/integration_test_harness.dart';
import 'helpers/pump_until.dart';
import 'helpers/vault_flows.dart';
import 'helpers/widget_finders.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('Page tabs', () {
    integrationTestWidgets('Dirty tab shows circle, hover reveals close icon, tap closes tab', (tester, app) async {
      await createVaultViaUi(tester, vaultName: 'HoverVault', parentDir: app.parentPath);

      await tester.tap(findEditorBlock());
      await tester.pumpAndSettle();

      await enterTextViaIme(tester, 'h');
      await pumpUntilBranchDurable(tester);

      expect(findTabUnsavedIndicator('welcome'), findsOneWidget);
      expect(findTabCloseButton('welcome'), findsNothing);

      final gesture1 = await hoverOver(tester, findTabUnsavedIndicator('welcome'));

      expect(findTabUnsavedIndicator('welcome'), findsNothing);
      expect(findTabCloseButton('welcome'), findsOneWidget);

      await hoverAway(tester, gesture1);

      expect(findTabUnsavedIndicator('welcome'), findsOneWidget);
      expect(findTabCloseButton('welcome'), findsNothing);

      final gesture2 = await hoverOver(tester, findTabUnsavedIndicator('welcome'));
      await tester.tap(findTabCloseButton('welcome'));
      await tester.pumpAndSettle();
      await hoverAway(tester, gesture2);

      expect(findTabWithTitle('welcome'), findsNothing);
      expect(find.text('Open a page to start editing'), findsOneWidget);
    });

    integrationTestWidgets('Closing non-active tab removes it from tab bar', (tester, app) async {
      await createVaultViaUi(tester, vaultName: 'MultiTabVault', parentDir: app.parentPath);

      expect(findTabWithTitle('welcome'), findsOneWidget);

      await tester.tap(findPagesPanelButton());
      await tester.pumpAndSettle();

      await tester.tap(findNewPageButton());
      await tester.pumpAndSettle();

      await tester.enterText(findPageRenameField(), 'second');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => findTabWithTitle('second').evaluate().isNotEmpty, what: 'second page tab');

      await tester.tap(findPagesPanelButton());
      await tester.pumpAndSettle();

      final secondPage = findPageInPanel('second');
      await tester.ensureVisible(secondPage);
      await tester.tap(secondPage);
      await tester.pumpAndSettle();

      expect(findTabWithTitle('welcome'), findsOneWidget);
      expect(findTabWithTitle('second'), findsOneWidget);

      await tester.tap(findTabCloseButton('welcome'));
      await tester.pumpAndSettle();

      expect(findTabWithTitle('welcome'), findsNothing);
      expect(findTabWithTitle('second'), findsOneWidget);
    });
  });
}
