// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:command_it/command_it.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/page_system/page_catalog_service.dart';
import 'package:noetec/systems/page_system/page_rename_controller.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:noetec/view/widgets/content_panel/pages_panel.dart';

import '../../../../helpers/test_fakes.dart';
import '../../../../helpers/vault_runtime_harness.dart' show StubRegistryService, StubTrustStore, StubUserService;

class _FakePageCatalogService extends PageCatalogService {
  _FakePageCatalogService(super.vaultSystem, super.pageSystem, super.sync);

  final renamed = <(String, String)>[];

  @override
  Future<String> renamePage(String pageId, String newTitle) async {
    renamed.add((pageId, newTitle));
    return pageId;
  }
}

void main() {
  setUp(() {
    Command.globalExceptionHandler = (_, _) {};
  });

  tearDown(() async {
    await GetIt.instance.reset();
  });

  testWidgets('Escape cancels the inline rename without committing and does not commit on focus loss', (tester) async {
    final deviceService = FakeDeviceService();
    final vault = createTestVaultSystem(deviceService: deviceService);
    final pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vault);
    final sync = VaultRuntimeAdapter(
      vaultSystem: vault,
      indexSystem: IndexSystem(spawnWorkerIsolate: false),
      registry: StubRegistryService(),
      userService: StubUserService(const UserIdentity(userId: 'user', name: 'Owner', publicKey: 'public'), 'private'),
      deviceService: deviceService,
      trustStore: StubTrustStore('owner'),
      crypto: CryptoServiceImpl(),
      idService: IdServiceImpl(),
      hlcService: HlcServiceImpl(vault, deviceService),
    );
    final catalogService = _FakePageCatalogService(vault, pageSystem, sync);
    final rename = PageRenameController(catalogService, vault);
    catalogService.entries.add(const PageCatalogEntry(name: 'welcome', pageId: 'p1'));

    GetIt.instance.registerSingleton<VaultSystem>(vault);
    GetIt.instance.registerSingleton<PageSystem>(pageSystem);
    GetIt.instance.registerSingleton<PageCatalogService>(catalogService);
    GetIt.instance.registerSingleton<PageRenameController>(rename);
    addTearDown(() {
      rename.dispose();
      catalogService.dispose();
      pageSystem.dispose();
      sync.dispose();
      vault.dispose();
    });

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SizedBox(width: 280, child: PagesPanel())),
      ),
    );
    rename.beginCommand.run('p1');
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsOneWidget);
    expect(rename.activePageId.value, 'p1');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsNothing);
    expect(rename.activePageId.value, isNull);
    expect(catalogService.renamed, isEmpty);
  });
}
