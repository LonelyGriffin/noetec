// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/view/widgets/editor_area.dart';

import '../../../../helpers/test_fakes.dart';
import '../../../../helpers/vault_runtime_harness.dart' show StubRegistryService, StubTrustStore, StubUserService;

void main() {
  testWidgets('recovery error is copyable and only writer loss offers a new identity', (tester) async {
    await GetIt.instance.reset();
    Map<String, dynamic>? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = Map<String, dynamic>.from(call.arguments as Map);
        return null;
      }
      if (call.method == 'Clipboard.getData') return clipboard;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final fileSystem = FakeFileSystemService();
    final deviceService = FakeDeviceService();
    final vault = createTestVaultSystem(fileSystem: fileSystem, deviceService: deviceService);
    final index = IndexSystem(spawnWorkerIsolate: false);
    final sync = VaultRuntimeAdapter(
      vaultSystem: vault,
      indexSystem: index,
      registry: StubRegistryService(),
      userService: StubUserService(const UserIdentity(userId: 'user', name: 'Owner', publicKey: 'public'), 'private'),
      deviceService: deviceService,
      trustStore: StubTrustStore('owner'),
      crypto: CryptoServiceImpl(),
      idService: IdServiceImpl(),
      hlcService: HlcServiceImpl(vault, deviceService),
    );
    GetIt.instance.registerSingleton<VaultRuntimeAdapter>(sync);

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: StorageRecoveryBanner())));
    sync.recoveryError.value = 'index failed with a copyable diagnostic';
    await tester.pump();

    expect(find.text('Copy error'), findsOneWidget);
    expect(find.text('Start a new device identity'), findsNothing);
    await tester.tap(find.text('Copy error'));
    await tester.pump();
    expect(clipboard?['text'], 'index failed with a copyable diagnostic');

    sync.writerStateRecoveryRequired.value = true;
    sync.recoveryError.value = 'writer state is lost';
    await tester.pump();
    expect(find.text('Start a new device identity'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await GetIt.instance.reset();
    await sync.dispose();
    await index.dispose();
    vault.dispose();
    await tester.pump(const Duration(milliseconds: 100));
  });
}
