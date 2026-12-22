// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/user_input_system/user_input_service.dart';
import 'package:noetec/view/widgets/editor/text_block_render_widget.dart';
import 'package:noetec/view/widgets/editor_area.dart';

import '../../../helpers/test_fakes.dart';
import '../../../helpers/vault_runtime_harness.dart' show StubRegistryService, StubTrustStore, StubUserService;

void main() {
  testWidgets('tabs are keyed by page.id so duplicate titles keep independent tab state', (tester) async {
    await GetIt.instance.reset();
    final deviceService = FakeDeviceService()..setDevice(DeviceIdentity(uuid: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee', name: 'dev', createdAt: DateTime(2026), lastHlc: null));
    final vault = createTestVaultSystem(deviceService: deviceService);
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
    final pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vault);
    final persistence = PersistenceSystem(pageSystem: pageSystem, sync: sync, vaultSystem: vault);
    GetIt.instance
      ..registerSingleton<PageSystem>(pageSystem)
      ..registerSingleton<PersistenceSystem>(persistence)
      ..registerSingleton<VaultRuntimeAdapter>(sync)
      ..registerSingleton<UserInputService>(UserInputService(pageSystem, persistence));

    for (final id in ['p1', 'p2']) {
      final page = PageEntity(id: id, rootProps: {'title': 'duplicate'});
      page.addBlock(
        TextBlockEntity(
          id: '$id-b1',
          segments: [const TextSegment(text: 'body')],
        ),
        null,
      );
      pageSystem.openPages[id] = page;
    }
    pageSystem.activePageId.value = 'p1';

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: EditorArea())));

    expect(find.byKey(const ValueKey('tab-p1')), findsOneWidget);
    expect(find.byKey(const ValueKey('tab-p2')), findsOneWidget);

    pageSystem.closePage('p2');
    await tester.pump();

    expect(find.byKey(const ValueKey('tab-p1')), findsOneWidget);
    expect(find.byKey(const ValueKey('tab-p2')), findsNothing);
    expect(find.text('duplicate'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await GetIt.instance.reset();
    pageSystem.dispose();
    vault.dispose();
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('switching pages while focused rebinds the IME connection to the new page text', (tester) async {
    await GetIt.instance.reset();
    final deviceService = FakeDeviceService()..setDevice(DeviceIdentity(uuid: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee', name: 'dev', createdAt: DateTime(2026), lastHlc: null));
    final vault = createTestVaultSystem(deviceService: deviceService);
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
    final pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vault);
    final persistence = PersistenceSystem(pageSystem: pageSystem, sync: sync, vaultSystem: vault);
    GetIt.instance
      ..registerSingleton<PageSystem>(pageSystem)
      ..registerSingleton<PersistenceSystem>(persistence)
      ..registerSingleton<VaultRuntimeAdapter>(sync)
      ..registerSingleton<UserInputService>(UserInputService(pageSystem, persistence));

    for (final entry in {'p1': 'alpha text', 'p2': 'beta text'}.entries) {
      final page = PageEntity(id: entry.key, rootProps: {'title': entry.key});
      page.addBlock(
        TextBlockEntity(
          id: '${entry.key}-b1',
          segments: [TextSegment(text: entry.value)],
        ),
        null,
      );
      pageSystem.openPages[entry.key] = page;
    }
    pageSystem.activePageId.value = 'p1';

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: EditorArea())));
    await tester.tap(find.byType(TextBlockRenderWidget).first);
    await tester.pump();

    expect(tester.testTextInput.hasAnyClients, isTrue);
    expect(tester.testTextInput.editingState?['text'], 'alpha text');

    await tester.tap(find.byKey(const ValueKey('tab-p2')));
    await tester.pump();

    expect(pageSystem.activePageId.value, 'p2');
    expect(tester.testTextInput.hasAnyClients, isTrue, reason: 'editor focus survives switching tabs');
    expect(tester.testTextInput.editingState?['text'], 'beta text');

    final clientCall = tester.testTextInput.log.lastWhere((call) => call.method == 'TextInput.setClient');
    final clientId = (clientCall.arguments as List<dynamic>)[0] as int;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.textInput.name,
      SystemChannels.textInput.codec.encodeMethodCall(
        MethodCall('TextInputClient.updateEditingStateWithDeltas', [
          clientId,
          {
            'deltas': [
              {'oldText': 'beta text', 'deltaText': '!', 'deltaStart': 9, 'deltaEnd': 9, 'selectionBase': 10, 'selectionExtent': 10, 'composingBase': -1, 'composingExtent': -1},
            ],
          },
        ]),
      ),
      (_) {},
    );
    await tester.pump();

    expect((pageSystem.openPages['p2']!.rootBlocks.single as TextBlockEntity).computeAllSegmentsText(), 'beta text!');
    expect((pageSystem.openPages['p1']!.rootBlocks.single as TextBlockEntity).computeAllSegmentsText(), 'alpha text');

    await tester.pumpWidget(const SizedBox.shrink());
    await GetIt.instance.reset();
    pageSystem.dispose();
    vault.dispose();
    await tester.pump(const Duration(milliseconds: 50));
  });
}
