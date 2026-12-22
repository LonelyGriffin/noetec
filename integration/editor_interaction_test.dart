// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/entity/page/block/text/text.dart';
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

  group('Page tabs', () {
    integrationTestWidgets('a closed dirty tab keeps its unpublished branch and can be saved after reopening', (tester, app) async {
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'HoverVault', parentDir: app.parentPath);

      await tester.tap(findEditorBlock());
      await tester.pumpAndSettle();

      await enterTextViaIme(tester, 'dirty-tab-marker');
      await pumpUntilBranchDurable(tester);
      final unsavedText = activePageText();
      expect(journalContains(vaultRoot, 'dirty-tab-marker'), isFalse);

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

      await openPageViaUi(tester, 'welcome');
      expect(activePageText(), unsavedText);
      expect(findTabUnsavedIndicator('welcome'), findsOneWidget);
      expect(journalContains(vaultRoot, 'dirty-tab-marker'), isFalse);
      await saveWithCtrlS(tester);
      expect(journalContains(vaultRoot, 'dirty-tab-marker'), isTrue);
      expectNoPendingRecovery();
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

  group('Page identity and titles', () {
    integrationTestWidgets('pages with the same title keep independent identities and content', (tester, app) async {
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'DuplicateTitlesVault', parentDir: app.parentPath);
      final pageIds = <String>[];

      for (var index = 0; index < 3; index++) {
        final pageId = await createPageViaUi(tester, 'untitled');
        pageIds.add(pageId);
        await tester.tap(findEditorBlock());
        await enterTextViaIme(tester, 'duplicate-content-$index');
        await pumpUntilBranchDurable(tester);
        await saveActivePageWithCtrlS(tester);
      }

      expect(pageIds.toSet(), hasLength(3));
      expect(Directory(p.join(vaultRoot, 'pages')).existsSync(), isFalse);
      await openSettingsAndWait(tester);
      await openAnotherVaultViaUi(tester);
      await openRecentVault(tester, 'DuplicateTitlesVault', vaultRoot);

      for (var index = 0; index < pageIds.length; index++) {
        await openPageByIdViaUi(tester, pageIds[index]);
        expect(activePageText(), contains('duplicate-content-$index'));
        expect(findTabUnsavedIndicator('untitled'), findsNothing);
      }
    });

    integrationTestWidgets('rename accepts literal titles and cancellation without changing page identity', (tester, app) async {
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'RenameVault', parentDir: app.parentPath);
      final pageId = await createPageViaUi(tester, 'entered');

      await beginPageRenameViaUi(tester, pageId);
      await tester.enterText(findPageRenameField(), 'canceled');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(findPageRenameField(), findsNothing);
      expect(findTabWithTitle('entered'), findsOneWidget);

      await beginPageRenameViaUi(tester, pageId);
      await tester.enterText(findPageRenameField(), 'a/b');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => findTabWithTitle('a/b').evaluate().isNotEmpty, what: 'slash title');

      await beginPageRenameViaUi(tester, pageId);
      await tester.enterText(findPageRenameField(), r'a\b:c*');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => findTabWithTitle(r'a\b:c*').evaluate().isNotEmpty, what: 'literal special-character title');

      final duplicateWelcomeId = await createPageViaUi(tester, 'welcome');
      expect(duplicateWelcomeId, isNot(pageId));
      expect(findTabWithTitle('welcome'), findsNWidgets(2));

      await beginPageRenameViaUi(tester, pageId);
      await tester.enterText(findPageRenameField(), 'renamed');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => findTabWithTitle('renamed').evaluate().isNotEmpty, what: 'renamed tab');
      expect(GetIt.instance<PageSystem>().openPages.containsKey(pageId), isTrue);
      expect(File(p.join(vaultRoot, '.noetec', 'session.json')).readAsStringSync(), contains(pageId));
      expect(Directory(p.join(vaultRoot, 'pages')).existsSync(), isFalse);
    });
  });

  group('Text input', () {
    integrationTestWidgets('clipboard selection and block split survive a save and restart', (tester, app) async {
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'ClipboardVault', parentDir: app.parentPath);
      final originalBlockId = GetIt.instance<PageSystem>().getActivePage()!.rootBlocks.single.id;
      await tester.tap(findEditorBlock());
      await sendCtrlShortcut(tester, LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();
      await enterTextViaIme(tester, 'hello world');

      await sendCtrlShortcut(tester, LogicalKeyboardKey.keyA);
      await sendCtrlShortcut(tester, LogicalKeyboardKey.keyC);
      await sendCtrlShortcut(tester, LogicalKeyboardKey.keyX);
      await pumpUntil(tester, () => activePageText().isEmpty, what: 'selected text to be cut');
      final clipboard = await Clipboard.getData(Clipboard.kTextPlain);
      expect(clipboard?.text, 'hello world');

      await sendCtrlShortcut(tester, LogicalKeyboardKey.keyV);
      await pumpUntil(tester, () => activePageText() == 'hello world', what: 'clipboard text to be pasted');
      await sendCtrlShortcut(tester, LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();
      expect(activePageText(), isEmpty);
      expect(GetIt.instance<PageSystem>().getActivePage()!.rootBlocks.single.id, originalBlockId);

      await enterTextViaIme(tester, 'line one');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await enterTextViaIme(tester, 'line two');
      await pumpUntilBranchDurable(tester);
      final blocks = GetIt.instance<PageSystem>().getActivePage()!.rootBlocks;
      expect(blocks, hasLength(2));
      expect(blocks.first.id, originalBlockId);
      expect(blocks.last.id, isNot(originalBlockId));
      expect((blocks.first as TextBlockEntity).computeAllSegmentsText(), 'line one');
      expect((blocks.last as TextBlockEntity).computeAllSegmentsText(), 'line two');
      await saveActivePageWithCtrlS(tester);

      await app.restartApp(tester);
      await openRecentVault(tester, 'ClipboardVault', vaultRoot);
      final restoredBlocks = GetIt.instance<PageSystem>().getActivePage()!.rootBlocks;
      expect(restoredBlocks, hasLength(2));
      expect((restoredBlocks.first as TextBlockEntity).computeAllSegmentsText(), 'line one');
      expect((restoredBlocks.last as TextBlockEntity).computeAllSegmentsText(), 'line two');
      expectNoPendingRecovery();
    });
  });
}
