// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Production sync harness: real VaultRuntimeAdapter + PersistenceSystem +
// PageSystem + IndexSystem + writer state + segments/seals + merge over a real
// temporary vault directory. Only the identity/registry edges are stubs with
// fixed keys, so every byte on disk is real.

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/selection.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/registry_system/registry_service.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

import 'test_fakes.dart';

/// Deterministic UUID generator: run A and run B with fresh counters produce
/// the same id sequence, which is what makes the split-replay byte comparison
/// meaningful.
final class DeterministicIds implements IIdService {
  DeterministicIds();

  int _counter = 0;

  @override
  String generateId() {
    final n = _counter++;
    return '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';
  }
}

final class StubUserService implements IUserService {
  StubUserService(this.identity, this.privateKey);

  final UserIdentity identity;

  final String privateKey;

  @override
  UserIdentity? get currentIdentity => identity;

  @override
  Future<CreatedIdentity> createIdentity(String vaultRootPath, String vaultId, {String name = 'Default User'}) => throw UnimplementedError();

  @override
  Future<UserIdentity> restoreIdentity(String vaultRootPath, String vaultId, String mnemonic, {String? userId}) => throw UnimplementedError();

  @override
  Future<UserIdentity?> loadIdentity(String vaultRootPath) async => identity;

  @override
  Future<String> identityPrivateKeyFor(String vaultId, String userId) async => privateKey;

  @override
  Future<void> deleteIdentity(String vaultRootPath) async {}

  @override
  void clear() {}
}

final class StubDeviceService implements IDeviceService {
  StubDeviceService(this.device);

  DeviceIdentity device;

  @override
  DeviceIdentity? get currentDevice => device;

  @override
  Future<DeviceIdentity> ensureDevice(String vaultRootPath, String vaultId) async => device;

  @override
  Future<DeviceIdentity> resetDeviceIdentity(String vaultRootPath, String newUuid, String name) async {
    device = DeviceIdentity(uuid: newUuid, name: name, createdAt: DateTime.now(), lastHlc: null);
    return device;
  }

  @override
  Future<DeviceIdentity> renameDevice(String vaultRootPath, String newName) async {
    device = device.withName(newName);
    return device;
  }

  @override
  Future<void> updateLastHlc(String vaultRootPath, String hlcKey) async {
    device = device.withLastHlc(hlcKey);
  }

  @override
  void clear() {}
}

final class StubTrustStore implements ITrustStore {
  StubTrustStore(this.ownerKey);

  final String ownerKey;

  @override
  Future<TrustDecision> observeKey(String vaultRootPath, String identifier, String publicKeyBase64Url) async =>
      publicKeyBase64Url == ownerKey ? TrustVerified(key: publicKeyBase64Url) : TrustUntrusted(key: publicKeyBase64Url);

  @override
  Future<void> establishKey(String vaultRootPath, String identifier, String publicKeyBase64Url) async {}

  @override
  Future<void> confirmKey(String vaultRootPath, String identifier, String publicKeyBase64Url) async {}

  @override
  Future<void> removeKey(String vaultRootPath, String identifier) async {}

  @override
  Future<void> reset(String vaultRootPath) async {}

  @override
  Future<Map<String, String>> pinnedKeys(String vaultRootPath) async => {kVaultOwnerKeyId: ownerKey};
}

final class StubRegistryService implements IRegistryService {
  @override
  Future<RegistryReconcileReport> reconcileUserRegistry() => throw UnimplementedError();

  @override
  Future<RegistryReconcileReport> reconcileDeviceRegistry(String userId) => throw UnimplementedError();

  @override
  Future<UserRegistry?> loadUserRegistry() => throw UnimplementedError();

  @override
  Future<DeviceRegistry?> loadDeviceRegistry(String userId) => throw UnimplementedError();

  @override
  Future<UserRegistry> addUser({required String userId, required String name, required String publicKey, List<String> permissions = const []}) => throw UnimplementedError();

  @override
  Future<UserRegistry> revokeUser(String userId) => throw UnimplementedError();

  @override
  Future<UserRegistry> rotateUserKey({required String userId, required String newPublicKey}) => throw UnimplementedError();

  @override
  Future<DeviceRegistry> addDevice({required String deviceId, required String name}) => throw UnimplementedError();

  @override
  Future<DeviceRegistry> revokeDevice(String deviceId) => throw UnimplementedError();
}

/// One bound "device": the whole production page/save/sync stack over
/// [root]. [transportTarget] overrides the peer `.sync` root the sync rounds
/// read from (the production default is the vault's own `.sync`, i.e. the
/// shared-folder model).
final class RuntimeTestDevice {
  RuntimeTestDevice._(this.root, this.user, this.device, this.ids);

  final Directory root;
  final UserIdentity user;
  final DeviceIdentity device;
  final DeterministicIds ids;

  late final VaultSystem vaultSystem;
  late final IndexSystem index;
  late final PageSystem pageSystem;
  late final HlcServiceImpl hlc;
  late final VaultRuntimeAdapter sync;
  late final PersistenceSystem persistence;

  String get vaultRootPath => root.path;

  String get syncRootPath => p.join(root.path, '.sync');

  StreamId get streamId => sync.ownStreamId!;

  static Future<RuntimeTestDevice> bind(
    Directory root, {
    required UserIdentity user,
    required String privateKey,
    required DeviceIdentity device,
    required String ownerPublicKey,
    String? transportTarget,
    SyncTransport Function(String syncRoot)? transportFactory,
    SegmentPublisher? segmentPublisher,
    SegmentFileBytesLoader? segmentFileBytesLoader,
    int activeSegmentRotationThreshold = activeSegmentRotationBytes,
    bool openIndex = true,
    Duration syncDebounce = const Duration(milliseconds: 50),

    /// The explicit vault-creation intent: true ONLY for the bind that
    /// follows THIS device creating the vault (its welcome page). Joined
    /// devices on an existing vault pass false — never a page heuristic.
    bool isVaultCreation = false,
  }) async {
    final bound = RuntimeTestDevice._(root, user, device, DeterministicIds());
    final deviceService = StubDeviceService(device);
    final fileSystem = FileSystemServiceImpl();

    // A VaultSystem fake for the notifiers only: VaultRuntimeAdapter drives real IO
    // itself; the vault commands are not exercised here.
    bound.vaultSystem = VaultSystem(FakeFileSystemService(), FakeRecentVaultsStore(), bound.ids, deviceService, onVaultCreated: (_) async {});
    bound.index = IndexSystem(spawnWorkerIsolate: false);
    if (openIndex) {
      await bound.index.openForVault(root.path);
    }
    bound.pageSystem = PageSystem(bound.ids, fileSystem, bound.vaultSystem, storageReady: () => bound.sync.ready, pageSource: () => bound.sync);
    bound.hlc = HlcServiceImpl(bound.vaultSystem, deviceService);
    bound.sync = VaultRuntimeAdapter(
      vaultSystem: bound.vaultSystem,
      indexSystem: bound.index,
      registry: StubRegistryService(),
      userService: StubUserService(user, privateKey),
      deviceService: deviceService,
      trustStore: StubTrustStore(ownerPublicKey),
      crypto: CryptoServiceImpl(),
      idService: bound.ids,
      hlcService: bound.hlc,
      transportFactory: transportFactory ?? (transportTarget == null ? null : (_) => FileSyncTransport(remoteSyncRoot: transportTarget)),
      segmentPublisher: segmentPublisher,
      segmentFileBytesLoader: segmentFileBytesLoader,
      syncDebounce: syncDebounce,
      activeSegmentRotationThreshold: activeSegmentRotationThreshold,
      vaultCreatedOverride: isVaultCreation ? (_) => true : null,
    )..init();
    bound.persistence = PersistenceSystem(pageSystem: bound.pageSystem, sync: bound.sync, vaultSystem: bound.vaultSystem);

    await Directory(p.join(root.path, '.sync', 'streams')).create(recursive: true);
    await Directory(p.join(root.path, '.sync', 'blobs', 'sha256')).create(recursive: true);

    bound.vaultSystem.currentVault.value = VaultEntity(id: 'vault-${device.uuid}', name: 'test', rootPath: root.path, createdAt: DateTime.now());
    await bound.sync.ready;
    return bound;
  }

  Future<void> dispose() async {
    await persistence.dispose();
    await sync.dispose();
    await index.dispose();
    pageSystem.dispose();
    vaultSystem.dispose();
  }
}

Future<void> copyStreams(String fromSyncRoot, String toSyncRoot, {bool replaceExisting = true}) async {
  final from = Directory(p.join(fromSyncRoot, 'streams'));
  if (!await from.exists()) return;
  for (final entity in from.listSync()) {
    if (entity is! Directory) continue;
    final target = Directory(p.join(toSyncRoot, 'streams', p.basename(entity.path)));
    if (replaceExisting && await target.exists()) await target.delete(recursive: true);
    await target.create(recursive: true);
    for (final file in entity.listSync()) {
      if (file is File) {
        await file.copy(p.join(target.path, p.basename(file.path)));
      }
    }
  }
}

Future<String> welcomeBlockId(VaultRuntimeAdapter sync) async {
  final state = sync.mergeState;
  final pageId = state.blocks.entries
      .firstWhere((entry) => entry.value.type.headKeys.length == 1 && entry.value.type.versions[entry.value.type.headKeys.first]?.value == 'page')
      .key;
  return MergeEngine().orderedChildren(state, pageId).single;
}

Future<SavePublication> saveContentEdit(RuntimeTestDevice dev, String blockId, String newText) {
  final txId = TransactionId(dev.streamId, dev.sync.writerState!.ownHead.lastSeq + 1);
  final base = dev.sync.captureBase(blockId);
  final changes = SaveTransactionBuilder(schemas: dev.sync.mergeState.schemas).buildChanges(
    txId: txId,
    base: [base],
    current: [
      BlockSaveState(
        blockId: blockId,
        type: 'paragraph',
        content: [
          {'type': 'text', 'text': newText},
        ],
        parentId: base.parentId,
        orderKey: base.orderKey,
      ),
    ],
  );
  return dev.sync.publishSave(changes: changes, affectedBlockIds: [blockId], txId: txId);
}

Future<String> welcomePageId(RuntimeTestDevice dev) async {
  for (final page in dev.sync.listPages()) {
    if (page.rootProps['title'] == 'welcome') return page.pageId;
  }
  throw StateError('no welcome page');
}

/// Types [text] at the end of [blockId] on the open page through the real
/// editing subsystem (dispatches the action like the UI does).
Future<void> typeAtEnd(RuntimeTestDevice dev, String pageId, String blockId, String text) async {
  final page = dev.pageSystem.openPages[pageId]!;
  final block = page.getBlockById(blockId) as TextBlockEntity;
  dev.pageSystem.activePageId.value = pageId;
  page.selection.value = SingleCursorSelectionEntity(
    cursorPos: CursorPositionInTextBlock(blockId: blockId, segmentIndex: 0, offset: block.computeAllSegmentsText().length),
  );
  dev.pageSystem.editing.insertText(block.computeAllSegmentsText().length, text);
}

String readPageText(RuntimeTestDevice dev, String pageId) {
  final page = dev.sync.readPage(pageId)!;
  return page.blocks.expand((block) => block.segments ?? const <InlineValue>[]).map((inline) => inline.fields['text'] ?? '').join();
}

Future<String> welcomePageText(RuntimeTestDevice dev) async {
  final pageId = await welcomePageId(dev);
  return readPageText(dev, pageId);
}

/// A convergence fingerprint of a merge-state: SHA-256 of its canonical
/// snapshot bytes — identical for the same verified history on every device
/// and across restarts.
String mergeStateFingerprint(MergeState state) => sha256.convert(canonicalJson.encode(state.canonicalSnapshot(includeCoveredMetadata: false))).toString();

Future<void> settleSync(RuntimeTestDevice dev) async {
  await waitForCondition(() => !dev.sync.isSyncRoundRunning, what: 'initial sync round to finish');
  await dev.sync.runSyncRound();
}

/// Runs one sync round on [dev], retrying while the immediate post-bind round
/// is still in flight (a concurrent [VaultRuntimeAdapter.runSyncRound] returns null).
Future<SyncRoundResult> runIdleSyncRound(RuntimeTestDevice dev, {Duration timeout = const Duration(seconds: 10)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final round = await dev.sync.runSyncRound();
    if (round != null) return round;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('timed out waiting for a sync round');
}

Future<void> waitForCondition(bool Function() condition, {String what = 'condition'}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('timed out waiting for $what');
}
