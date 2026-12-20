// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Stage-7 critical test 2: real synchronization of two vault roots (two
// devices of the owner) through the shared `.sync` area, a concurrent
// content conflict, and its EXPLICIT resolution by a separate transaction
// whose base covers every resolved version — which the other device then
// accepts through the ordinary merge. No automatic text merge anywhere.

// ignore: depend_on_referenced_packages
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';

import 'stage7_harness.dart';
import 'sync_v3_stage4_harness.dart' show buildRegistries, createVault, dev1, dev2, userA;

void main() {
  late Directory tempDir;
  Stage7Device? deviceA;
  Stage7Device? deviceB;

  /// Appends [suffix] to the block's current saved text (the way an editor
  /// "type more" save behaves), keeping everything else at base.
  Future<void> appendContentEdit(Stage7Device dev, String blockId, String suffix) async {
    final store = dev.sync.writerState!;
    final streamId = dev.streamId;
    final txId = TransactionId(streamId, store.ownHead.lastSeq + 1);
    final base = dev.sync.captureBase(blockId);
    final currentText = ((base.content as List<Object?>?) ?? const []).whereType<Map<String, Object?>>().map((inline) => inline['text'] ?? '').join();
    final changes = SaveTransactionBuilder(schemas: dev.sync.mergeState.schemas).buildChanges(
      txId: txId,
      base: [base],
      current: [
        BlockSaveState(
          blockId: blockId,
          type: 'paragraph',
          content: [
            {'type': 'text', 'text': '$currentText$suffix'},
          ],
          parentId: base.parentId,
          orderKey: base.orderKey,
        ),
      ],
    );
    await dev.sync.publishSave(changes: changes, affectedBlockIds: [blockId], txId: txId);
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-stage7-sync-');
  });

  tearDown(() async {
    await deviceA?.dispose();
    await deviceB?.dispose();
    deviceA = null;
    deviceB = null;
    await tempDir.delete(recursive: true);
  });

  test('two real vault roots sync through the shared .sync area; concurrent content edits conflict; an explicit resolution transaction settles both sides', () async {
    // Signed registries: owner userA with devices dev1 and dev2. The devices
    // sign with the registry owner key (same owner user on both devices).
    final registries = await buildRegistries();
    final ownerKeys = registries.ownerKeys;

    // Vault A: owner bootstrap state; vault B directory exists up front so
    // both transports can point at each other's shared `.sync` copy.
    final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

    deviceA = await Stage7Device.bind(
      vaultA.root,
      isVaultCreation: true,
      user: UserIdentity(userId: userA, name: 'Owner', publicKey: ownerKeys.publicKeyBase64Url),
      privateKey: ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: ownerKeys.publicKeyBase64Url,
      transportTarget: vaultB.syncRoot,
      syncDebounce: const Duration(hours: 1),
    );

    // The shared folder delivers A's stream to vault B before device B binds
    // (realistic external file sync delivery).
    await copyStreams(vaultA.syncRoot, vaultB.syncRoot, replaceExisting: false);

    deviceB = await Stage7Device.bind(
      vaultB.root,
      user: UserIdentity(userId: userA, name: 'Owner', publicKey: ownerKeys.publicKeyBase64Url),
      privateKey: ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: ownerKeys.publicKeyBase64Url,
      transportTarget: vaultA.syncRoot,
      syncDebounce: const Duration(hours: 1),
    );

    // B reconstructed A's welcome page from the delivered journal: exactly
    // ONE welcome page exists and B did not create a second one.
    expect(await welcomePageText(deviceB!), contains('Welcome to Noetec'));
    final pageRootsB = deviceB!.sync.mergeState.blocks.values.where((b) => b.type.headKeys.length == 1 && b.type.versions[b.type.headKeys.first]?.value == 'page').length;
    expect(pageRootsB, 1);

    final blockId = await welcomeBlockId(deviceA!.sync);

    // Binding starts a background sync round. Let it finish before creating
    // concurrent edits; otherwise B may receive A's edit before saving its own.
    await settleSync(deviceB!);

    // Concurrent edits on both devices BEFORE either syncs the other.
    await saveContentEdit(deviceA!, blockId, 'EDIT-FROM-A');
    await saveContentEdit(deviceB!, blockId, 'EDIT-FROM-B');

    // Both sides sync the other device: the concurrent content is preserved
    // as a conflict on BOTH (deterministic merge), never auto-merged.
    final roundA = await deviceA!.sync.runSyncRound();
    final roundB = await deviceB!.sync.runSyncRound();
    expect(roundA!.failures, isEmpty);
    expect(roundB!.failures, isEmpty);

    await waitForCondition(
      () => deviceA!.sync.fieldConflicts.value.length == 1 && deviceB!.sync.fieldConflicts.value.length == 1,
      what: 'both devices to surface the content conflict',
    );
    expect(deviceA!.sync.fieldConflicts.value, hasLength(1));
    expect(deviceB!.sync.fieldConflicts.value, hasLength(1));
    final conflictA = deviceA!.sync.fieldConflicts.value.single;
    expect(conflictA.blockId, blockId);
    expect(conflictA.field, 'content');
    expect(conflictA.versions, hasLength(2));

    // Explicit resolution on A: a separate transaction whose base covers
    // every resolved competing version (§5.1).
    await deviceA!.sync.resolveFieldConflict(conflictA, [
      {'type': 'text', 'text': 'RESOLVED-BY-OWNER'},
    ]);
    expect(deviceA!.sync.fieldConflicts.value, isEmpty);

    // B accepts the resolution through the ordinary merge.
    await deviceB!.sync.runSyncRound();
    expect(deviceB!.sync.fieldConflicts.value, isEmpty);

    // Both materialized pages converge to the resolved content.
    expect(await welcomePageText(deviceA!), contains('RESOLVED-BY-OWNER'));
    expect(await welcomePageText(deviceB!), contains('RESOLVED-BY-OWNER'));

    // A also picks up B's delivery of the resolution (A's rounds read B's
    // .sync copy — no fork, no suspension, idempotent re-delivery).
    final again = await deviceA!.sync.runSyncRound();
    expect(again!.failures, isEmpty);
    expect(deviceA!.sync.fieldConflicts.value, isEmpty);
  });

  test('clean open page adopts a remote revision without reopen; a dirty page is never rebased', () async {
    final registries = await buildRegistries();
    final vaultA = await createVault(Directory(tempDir.path), 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

    deviceA = await Stage7Device.bind(
      vaultA.root,
      isVaultCreation: true,
      user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
      privateKey: registries.ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      transportTarget: vaultB.syncRoot,
    );
    await copyStreams(vaultA.syncRoot, vaultB.syncRoot, replaceExisting: false);
    deviceB = await Stage7Device.bind(
      vaultB.root,
      user: UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
      privateKey: registries.ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      transportTarget: vaultA.syncRoot,
    );
    final a = deviceA!;
    final b = deviceB!;

    final blockId = await welcomeBlockId(a.sync);

    // A edits and FULLY SAVES, keeping the page OPEN and clean.
    final pageA = await a.pageSystem.loadPage((await _welcomePathOf(a)).$1);
    await _typeAtEnd(a, pageA.id, blockId, ' from-A');
    await a.persistence.saveAll();
    expect(a.persistence.saveStateOf(pageA.id).value.state, PageSaveState.clean);

    // B first receives A's save, then builds on the saved version.
    final bRound = await b.sync.runSyncRound();
    expect(bRound!.failures, isEmpty);
    await appendContentEdit(b, blockId, ' from-B');
    final round = await a.sync.runSyncRound();
    expect(round!.failures, isEmpty);
    // Round listeners (open-page adoption) are asynchronous to the round.
    await Future<void>.delayed(const Duration(milliseconds: 200));

    // The CLEAN open page adopts the remote revision without a reopen.
    expect(a.persistence.saveStateOf(pageA.id).value.state, PageSaveState.clean);
    final adopted = (a.pageSystem.openPages[pageA.id]!.rootBlocks.single as TextBlockEntity).computeAllSegmentsText();
    expect(adopted, contains('from-A'));
    expect(adopted, contains('from-B'));

    // A dirties the page again; the next remote update must NOT rebase it.
    await _typeAtEnd(a, pageA.id, blockId, ' local-dirty');
    expect(a.persistence.saveStateOf(pageA.id).value.state, PageSaveState.dirty);
    await appendContentEdit(b, blockId, ' second-from-B');
    final second = await a.sync.runSyncRound();
    expect(second!.failures, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final untouched = (a.pageSystem.openPages[pageA.id]!.rootBlocks.single as TextBlockEntity).computeAllSegmentsText();
    expect(untouched, contains('local-dirty'));
    expect(untouched, isNot(contains('second-from-B')));
    expect(a.persistence.saveStateOf(pageA.id).value.state, PageSaveState.dirty);
  });
}

/// Types [text] at the end of [blockId] on the open page through the real
/// editing subsystem (dispatches the action like the UI does).
Future<void> _typeAtEnd(Stage7Device dev, String pageId, String blockId, String text) async {
  final page = dev.pageSystem.openPages[pageId]!;
  final block = page.getBlockById(blockId) as TextBlockEntity;
  dev.pageSystem.activePageId.value = pageId;
  page.selection.value = SingleCursorSelectionEntity(
    cursorPos: CursorPositionInTextBlock(blockId: blockId, segmentIndex: 0, offset: block.computeAllSegmentsText().length),
  );
  dev.pageSystem.editing.insertText(block.computeAllSegmentsText().length, text);
}

Future<(String, String)> _welcomePathOf(Stage7Device dev) async {
  for (final page in dev.sync.listPages()) {
    if (page.rootProps['title'] == 'welcome') return (page.pageId, '');
  }
  throw StateError('no welcome page');
}
