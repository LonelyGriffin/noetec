// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:noetec/app/configure_di.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_system.dart';
import 'package:path/path.dart' as p;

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

  testWidgets('saved pages recover from the journal after the cache is deleted', (tester) async {
    final fileSystem = TestFileSystemService();
    final settings = InMemorySettingsService();
    final secureKeyStore = InMemorySecureKeyStore();
    final parentDir = await VaultFolderFixture.createEmpty();
    fileSystem.nextPickPath = parentDir.rootPath;
    await configureDI(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore);

    try {
      await pumpTestApp(tester);
      await tester.pumpAndSettle();
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'CacheRecoveryVault', parentDir: parentDir.rootPath);

      await tester.tap(findEditorBlock());
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pump(const Duration(milliseconds: 500));
      await saveWithCtrlS(tester);
      final savedText = activePageText();
      final cacheDir = Directory(p.join(vaultRoot, '.noetec', 'cache'));
      expect(cacheDir.existsSync(), isTrue);

      await shutdownTestApp(tester);
      await cacheDir.delete(recursive: true);
      expect(cacheDir.existsSync(), isFalse);
      await startTestApp(tester, fileSystem, settings, secureKeyStore);
      await openRecentVault(tester, 'CacheRecoveryVault', vaultRoot);

      expect(activePageText(), savedText);
      expect(findTabUnsavedIndicator('welcome'), findsNothing);
      expect(GetIt.instance<SyncV3System>().historyCoverageGap.value, isEmpty);
      expectNoPendingRecovery();
      await pumpUntil(tester, cacheDir.existsSync, what: 'cache to be rebuilt');
      expect(Directory(p.join(vaultRoot, 'pages')).existsSync(), isFalse);
    } finally {
      await shutdownTestApp(tester);
      await parentDir.dispose();
    }
  });

  testWidgets('lost writer state requires a new device identity and preserves journal pages', (tester) async {
    final fileSystem = TestFileSystemService();
    final settings = InMemorySettingsService();
    final secureKeyStore = InMemorySecureKeyStore();
    final parentDir = await VaultFolderFixture.createEmpty();
    fileSystem.nextPickPath = parentDir.rootPath;
    await configureDI(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore);

    try {
      await pumpTestApp(tester);
      await tester.pumpAndSettle();
      final vaultRoot = await createVaultViaUi(tester, vaultName: 'WriterRecoveryVault', parentDir: parentDir.rootPath);

      await tester.tap(findEditorBlock());
      await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
      await tester.pump(const Duration(milliseconds: 500));
      await saveWithCtrlS(tester);
      final savedText = activePageText();
      final oldDeviceId = GetIt.instance<IDeviceService>().currentDevice!.uuid;
      final oldStreamId = GetIt.instance<SyncV3System>().ownStreamId!;

      await shutdownTestApp(tester);
      final stateFile = File(WriterStateStore.stateFilePathFor(vaultRoot));
      await stateFile.rename('${stateFile.path}.backup');
      await startTestApp(tester, fileSystem, settings, secureKeyStore);

      await tester.tap(findRecentVaultEntry('WriterRecoveryVault'));
      await pumpUntil(tester, () => GetIt.instance<SyncV3System>().status.value == SyncV3Status.error, what: 'lost writer state to be reported');
      expect(find.text('Start a new device identity'), findsOneWidget);
      expect(find.text('Copy error'), findsOneWidget);
      expect(GetIt.instance<SyncV3System>().writerStateRecoveryRequired.value, isTrue);

      await tester.tap(find.text('Start a new device identity'));
      await pumpUntil(tester, () => GetIt.instance<SyncV3System>().status.value == SyncV3Status.ready, what: 'new device identity to recover storage');

      final sync = GetIt.instance<SyncV3System>();
      expect(sync.recoveryError.value, isNull);
      expect(sync.writerStateRecoveryRequired.value, isFalse);
      expect(GetIt.instance<IDeviceService>().currentDevice!.uuid, isNot(oldDeviceId));
      expect(sync.ownStreamId, isNot(oldStreamId));
      expect(sync.writerState!.ownHead.lastSeq, 0);

      await tester.tap(findPagesPanelButton());
      await pumpUntil(tester, () => findPageInPanel('welcome').evaluate().isNotEmpty, what: 'journal page catalog after recovery');
      await tester.tap(findPageInPanel('welcome'));
      await tester.pumpAndSettle();
      expect(activePageText(), savedText);
      expectNoPendingRecovery();
      expect(Directory(p.join(vaultRoot, 'pages')).existsSync(), isFalse);
    } finally {
      await shutdownTestApp(tester);
      await parentDir.dispose();
    }
  });
}
