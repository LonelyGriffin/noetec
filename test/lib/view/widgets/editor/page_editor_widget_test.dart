// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/page_edit_action.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/user_input_system/user_input_service.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:noetec/view/widgets/editor/page_editor_widget.dart';
import 'package:noetec/view/widgets/editor/text_block_render_widget.dart';

import '../../../../helpers/test_fakes.dart';
import '../../../../helpers/vault_runtime_harness.dart' show StubRegistryService, StubTrustStore, StubUserService;

class _NonTextBlock extends BlockEntity {
  _NonTextBlock({required super.id});
}

void main() {
  late VaultSystem vault;
  late IndexSystem index;
  late VaultRuntimeAdapter sync;
  late PageSystem pageSystem;
  late PersistenceSystem persistence;
  late PageEntity page;

  setUp(() async {
    await GetIt.instance.reset();
    final deviceService = FakeDeviceService()..setDevice(DeviceIdentity(uuid: 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee', name: 'dev', createdAt: DateTime(2026), lastHlc: null));
    vault = createTestVaultSystem(deviceService: deviceService);
    index = IndexSystem(spawnWorkerIsolate: false);
    final hlc = HlcServiceImpl(vault, deviceService);
    sync = VaultRuntimeAdapter(
      vaultSystem: vault,
      indexSystem: index,
      registry: StubRegistryService(),
      userService: StubUserService(const UserIdentity(userId: 'user', name: 'Owner', publicKey: 'public'), 'private'),
      deviceService: deviceService,
      trustStore: StubTrustStore('owner'),
      crypto: CryptoServiceImpl(),
      idService: IdServiceImpl(),
      hlcService: hlc,
    );
    pageSystem = PageSystem(FakeIdService(), FakeFileSystemService(), vault);
    persistence = PersistenceSystem(pageSystem: pageSystem, sync: sync, vaultSystem: vault);
    final input = UserInputService(pageSystem, persistence);
    GetIt.instance.registerSingleton<PageSystem>(pageSystem);
    GetIt.instance.registerSingleton<UserInputService>(input);

    page = PageEntity(id: 'p1');
    page.addBlock(
      TextBlockEntity(
        id: 'b1',
        segments: [const TextSegment(text: 'hello world')],
      ),
      null,
    );
    page.addBlock(
      TextBlockEntity(
        id: 'b2',
        segments: [const TextSegment(text: 'second')],
      ),
      'b1',
    );
    pageSystem.openPages['p1'] = page;
    pageSystem.activePageId.value = 'p1';
  });

  tearDown(() async {
    await GetIt.instance.reset();
    await persistence.dispose();
    pageSystem.dispose();
    await sync.dispose();
    await index.dispose();
    vault.dispose();
  });

  testWidgets('splitting and merging blocks rebuilds the ListView immediately via structureVersion', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: PageEditorWidget(pageId: 'p1')),
      ),
    );
    expect(find.byType(TextBlockRenderWidget), findsNWidgets(2));

    page.selection.value = const SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));
    pageSystem.editing.applyAction('p1', const BlockSplitAction(blockId: 'b1', splitOffset: 5, newBlockId: 'b-split'));
    await tester.pump();

    expect(find.byType(TextBlockRenderWidget), findsNWidgets(3));
    expect(page.rootBlocks.map((b) => b.id), ['b1', 'b-split', 'b2']);

    pageSystem.editing.applyAction('p1', const DeleteTextBackAction(blockId: 'b-split', flatOffset: 0));
    await tester.pump();

    expect(find.byType(TextBlockRenderWidget), findsNWidgets(2));
    expect(page.rootBlocks.map((b) => b.id), ['b1', 'b2']);
  });

  testWidgets('renders a safe placeholder for unsupported non-text blocks', (tester) async {
    final nonText = _NonTextBlock(id: 'board-1');
    page.addBlock(nonText, 'b2');
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: PageEditorWidget(pageId: 'p1')),
      ),
    );

    expect(find.byType(TextBlockRenderWidget), findsNWidgets(2));
    expect(find.text('Unsupported block: _NonTextBlock'), findsOneWidget);
  });

  testWidgets('double tap selects the word and triple tap selects the whole block', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: PageEditorWidget(pageId: 'p1')),
      ),
    );
    final blockFinder = find.byType(TextBlockRenderWidget).first;
    final wordPoint = tester.getTopLeft(blockFinder) + const Offset(8, 6);

    await tester.tapAt(wordPoint);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(wordPoint);
    await tester.pump(const Duration(milliseconds: 50));

    var selection = page.selection.value as RangeSelectionEntity;
    expect(selection.anchor, const CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 0));
    expect(selection.extent, const CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 5));

    await tester.tapAt(wordPoint);
    await tester.pump(const Duration(milliseconds: 50));

    selection = page.selection.value as RangeSelectionEntity;
    expect(selection.anchor, const CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 0));
    expect(selection.extent, const CursorPositionInTextBlock(blockId: 'b1', segmentIndex: 0, offset: 11));
  });
}
