// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Stage-7 critical test 3: deterministic split replay. The split's new block
// ID is created ONCE at dispatch time, recorded in BlockSplitAction and the
// durable branch WAL; after a real restart the recovered branch replays to
// the same model, and the save transaction built from the replayed branch is
// IDENTICAL (change-for-change, canonical bytes) to the one the
// uninterrupted live session produced. Replay never generates a random ID.

// ignore: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/page_v4_file_name.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:path/path.dart' as p;

import 'stage7_harness.dart';

void main() {
  late Directory tempDir;

  const userId = '11111111-2222-3333-4444-555555555555';
  const deviceId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';

  late String ownerKey;
  late String ownerPublicKey;

  late Directory liveRoot;
  late Directory replayRoot;

  Stage7Device? device;

  Future<Stage7Device> bind(Directory root) {
    return Stage7Device.bind(
      root,
      isVaultCreation: true,
      user: UserIdentity(userId: userId, name: 'Owner', publicKey: ownerPublicKey),
      privateKey: ownerKey,
      device: DeviceIdentity(uuid: deviceId, name: 'dev1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: ownerPublicKey,
    );
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec-stage7-replay-');
    final keys = await CryptoServiceImpl().deriveIdentityKeyPair(List.filled(32, 7));
    ownerKey = keys.privateKeyBase64Url;
    ownerPublicKey = keys.publicKeyBase64Url;
    liveRoot = Directory(p.join(tempDir.path, 'live'));
    replayRoot = Directory(p.join(tempDir.path, 'replay'));
  });

  tearDown(() async {
    await device?.dispose();
    device = null;
    await tempDir.delete(recursive: true);
  });

  Future<String> welcomePath(Stage7Device dev) async {
    final pagesDir = Directory(p.join(dev.vaultRootPath, 'pages'));
    await for (final entity in pagesDir.list()) {
      if (entity is File && PageV4FileName.parse(p.basename(entity.path))?.title == 'welcome') {
        return p.posix.join('pages', p.basename(entity.path));
      }
    }
    throw StateError('no welcome projection');
  }

  /// The shared edit session: split the welcome paragraph at offset 7 and
  /// type into BOTH resulting blocks. Returns the ids the session produced.
  Future<({String newBlockId, String welcomeBlockId, String pageId})> editSession(Stage7Device dev) async {
    final path = await welcomePath(dev);
    final page = await dev.pageSystem.loadPage(path);
    final welcomeBlock = page.rootBlocks.single as TextBlockEntity;

    dev.pageSystem.activePageId.value = page.id;
    page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: welcomeBlock.id, segmentIndex: 0, offset: 7));
    dev.pageSystem.editing.splitBlock(7);
    final newBlockId = page.rootBlocks[1].id;

    page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: newBlockId, segmentIndex: 0, offset: 0));
    dev.pageSystem.editing.insertText(0, 'second-half ');

    page.selection.value = SingleCursorSelectionEntity(cursorPos: CursorPositionInTextBlock(blockId: welcomeBlock.id, segmentIndex: 0, offset: 7));
    dev.pageSystem.editing.insertText(7, 'first|');

    return (newBlockId: newBlockId, welcomeBlockId: welcomeBlock.id, pageId: page.id);
  }

  List<String> saveChangesCanonical(Stage7Device dev) {
    final entries = dev.sync.writerState!.activeSegmentEntries();
    final tx = const SyncTransactionCodec().decode(entries.last.txBytes);
    return [for (final change in tx.changes) utf8.decode(canonicalJson.encode(change.toJson()))];
  }

  test('split → edit → restart → replay → save produces the identical transaction changes as the uninterrupted live session', () async {
    // ---- Live run: edit and save in one uninterrupted session.
    device = await bind(liveRoot);
    final live = device!;
    final liveIds = await editSession(live);

    await live.persistence.savePage(liveIds.pageId);
    expect(live.persistence.saveStateOf(liveIds.pageId).value.state, PageSaveState.clean);
    final liveChanges = saveChangesCanonical(live);
    expect(live.sync.writerState!.pendingPublications(), isEmpty);
    await live.dispose();
    device = null;

    // ---- Replay run: same edits, but the app "crashes" before the save;
    // the durable branch WAL must carry the session across a restart.
    device = await bind(replayRoot);
    final replay = device!;
    final replayIds = await editSession(replay);

    // Same identities from the same deterministic id sequence.
    expect(replayIds.newBlockId, liveIds.newBlockId);

    // Let the branch WAL debounce flush, then hard-restart the runtime.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(replay.sync.writerState!.loadBranches().records, hasLength(1));
    await replay.dispose();
    device = null;

    device = await bind(replayRoot);
    final restarted = device!;

    // Recovery replays the branch inside loadPage, BEFORE pageOpened: the
    // model equals the live pre-save model, including the action-carried
    // split identity — nothing generated a random id during recovery.
    final page = await restarted.pageSystem.loadPage(await welcomePath(restarted));
    expect(page.rootBlocks, hasLength(2));
    expect(page.rootBlocks[0].id, replayIds.welcomeBlockId);
    expect(page.rootBlocks[1].id, replayIds.newBlockId);
    expect((page.rootBlocks[0] as TextBlockEntity).computeAllSegmentsText(), 'Welcomefirst|');
    expect((page.rootBlocks[1] as TextBlockEntity).computeAllSegmentsText(), startsWith('second-half '));
    expect((page.rootBlocks[1] as TextBlockEntity).computeAllSegmentsText(), contains('to Noetec!'));

    expect(restarted.persistence.saveStateOf(page.id).value.state, PageSaveState.dirty);
    await restarted.persistence.savePage(page.id);
    expect(restarted.persistence.saveStateOf(page.id).value.state, PageSaveState.clean);

    final replayChanges = saveChangesCanonical(restarted);

    // The decisive assertion: replay(WAL) == live model. Change-for-change,
    // canonical-byte equality — same created IDs, same bases, same values,
    // same order (HLC timestamps live outside the changes and are not part
    // of this comparison).
    expect(replayChanges, liveChanges);
    // One field change on the split source block + one creation carrying the
    // new block's final content (a created block is created with its latest
    // values, not created-then-edited).
    expect(replayChanges, hasLength(2));
  });
}
