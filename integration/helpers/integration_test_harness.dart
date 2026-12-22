// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/app/configure_di.dart';

import 'app_restart.dart';
import 'in_memory_secure_key_store.dart';
import 'in_memory_settings_service.dart';
import 'pump_test_app.dart';
import 'test_file_system_service.dart';
import 'vault_folder_fixture.dart';

/// Shared integration-test environment: a [TestFileSystemService] rooted at a
/// disposable parent folder, in-memory settings and secure key storage, and
/// [configureDI] wired before the app is pumped.
final class IntegrationTestHarness {
  IntegrationTestHarness._({required this.fileSystem, required this.settings, required this.secureKeyStore, required this.parentDir});

  final TestFileSystemService fileSystem;
  final InMemorySettingsService settings;
  final InMemorySecureKeyStore secureKeyStore;
  final VaultFolderFixture parentDir;

  String get parentPath => parentDir.rootPath;

  static Future<IntegrationTestHarness> create({bool configure = true}) async {
    final fileSystem = TestFileSystemService();
    final settings = InMemorySettingsService();
    final secureKeyStore = InMemorySecureKeyStore();
    final parentDir = await VaultFolderFixture.createEmpty();
    fileSystem.nextPickPath = parentDir.rootPath;
    if (configure) {
      await configureDI(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore);
    }
    return IntegrationTestHarness._(fileSystem: fileSystem, settings: settings, secureKeyStore: secureKeyStore, parentDir: parentDir);
  }

  static Future<IntegrationTestHarness> createUnconfigured() => create(configure: false);

  Future<void> startApp(WidgetTester tester, {Size? viewSize}) async {
    if (viewSize != null) {
      tester.view.physicalSize = viewSize;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }
    await pumpTestApp(tester);
    await tester.pumpAndSettle();
  }

  Future<void> restartApp(WidgetTester tester, {bool graceful = true}) => recreateApp(tester, fileSystem, settings, secureKeyStore, graceful: graceful);

  Future<void> startAppAfterShutdown(WidgetTester tester) => startTestApp(tester, fileSystem, settings, secureKeyStore);

  Future<void> dispose(WidgetTester tester) async {
    Object? shutdownError;
    StackTrace? shutdownStack;
    try {
      await shutdownTestApp(tester);
    } on Object catch (error, stackTrace) {
      shutdownError = error;
      shutdownStack = stackTrace;
    }
    try {
      await parentDir.dispose();
    } on Object {
      if (shutdownError == null) rethrow;
    }
    if (shutdownError != null) {
      Error.throwWithStackTrace(shutdownError, shutdownStack!);
    }
  }
}

/// Runs [body] with a fresh [IntegrationTestHarness], pumping the app and
/// always unmounting the widget tree, resetting DI, and deleting the
/// temporary parent folder afterwards.
void integrationTestWidgets(String description, Future<void> Function(WidgetTester tester, IntegrationTestHarness app) body, {Size? viewSize}) {
  testWidgets(description, (tester) async {
    var clipboardText = '';
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboardText = (call.arguments as Map<String, dynamic>)['text'] as String? ?? '';
        return null;
      }
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': clipboardText};
      }
      return null;
    });
    final app = await IntegrationTestHarness.create();
    try {
      await app.startApp(tester, viewSize: viewSize);
      await body(tester, app);
    } finally {
      await app.dispose(tester);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    }
  });
}
