// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/registry_system/registry_service_port.dart';
import 'package:noetec/systems/storage_engine/storage_ports.dart';
import 'package:noetec/systems/storage_engine/vault_writer.dart';
import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_area_watcher.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/journal_test_vault.dart';
import '../../../helpers/vault_runtime_harness.dart' show StubDeviceService, StubRegistryService, StubTrustStore, StubUserService;

final class _Clock implements StorageClock {
  var _ms = 1700000000000;

  @override
  Hlc now() => Hlc(physicalMs: _ms++, counter: 0, deviceId: 'a1b2c3d4');
}

final class _GatedSegmentPublisher implements SegmentPublisher {
  final Completer<void> entered = Completer<void>();
  final Completer<void> _release = Completer<void>();
  final SegmentPublisher _inner = IoSegmentPublisher();
  bool _armed = true;

  void release() {
    if (!_release.isCompleted) _release.complete();
  }

  @override
  Future<void> publishAtomic(String path, List<int> bytes) async {
    if (_armed) {
      _armed = false;
      entered.complete();
      await _release.future;
    }
    await _inner.publishAtomic(path, bytes);
  }
}

final class _ControllableIndex implements StorageIndex {
  _ControllableIndex(this._inner);

  final IndexSystem _inner;
  bool failLoadCache = false;
  Completer<void>? openForVaultEntered;
  Completer<void>? openForVaultGate;

  @override
  bool get isBound => _inner.isBound;

  @override
  Future<void> get ready => _inner.ready;

  @override
  String? get storageIndexError => _inner.storageIndexError;

  @override
  Stream<SyncFileEvent> get syncAreaEvents => _inner.syncAreaEvents;

  @override
  Future<void> openForVault(String vaultRoot) async {
    final entered = openForVaultEntered;
    final gate = openForVaultGate;
    if (entered != null && gate != null) {
      entered.complete();
      await gate.future;
    }
    await _inner.openForVault(vaultRoot);
  }

  @override
  Future<List<IndexStreamPosition>> positions() => _inner.positions();

  @override
  Future<MergeState?> loadMergeStateCache() {
    if (failLoadCache) {
      throw StateError('injected merge cache failure');
    }
    return _inner.loadMergeStateCache();
  }

  @override
  Future<IndexRebuildSummary> rebuildFromState(MergeState state, {List<IndexSegment> segments = const [], Set<String> availableBlobs = const {}}) =>
      _inner.rebuildFromState(state, segments: segments, availableBlobs: availableBlobs);

  @override
  Future<IndexRebuildSummary> applyTransactions({
    required MergeState state,
    required List<SyncTransaction> applied,
    List<IndexSegment> segments = const [],
    Set<String> availableBlobs = const {},
    List<IndexStreamPosition> positions = const [],
  }) => _inner.applyTransactions(state: state, applied: applied, segments: segments, availableBlobs: availableBlobs, positions: positions);

  @override
  Future<void> savePositions(List<IndexStreamPosition> positions) => _inner.savePositions(positions);
}

final class _AddDeviceRegistry implements IRegistryService {
  final StubRegistryService _inner = StubRegistryService();
  int addDeviceCalls = 0;
  bool failNextAddDevice = false;

  @override
  Future<DeviceRegistry> addDevice({required String deviceId, required String name}) async {
    addDeviceCalls++;
    if (failNextAddDevice) {
      failNextAddDevice = false;
      throw StateError('injected addDevice failure');
    }
    return const DeviceRegistry(
      version: 2,
      revision: Hlc(physicalMs: 1700000000200, counter: 0, deviceId: 'a1b2c3d4'),
      parent: null,
      userId: userA,
      devices: [],
      signature: '',
    );
  }

  @override
  Future<RegistryReconcileReport> reconcileUserRegistry() => _inner.reconcileUserRegistry();

  @override
  Future<RegistryReconcileReport> reconcileDeviceRegistry(String userId) => _inner.reconcileDeviceRegistry(userId);

  @override
  Future<UserRegistry?> loadUserRegistry() => _inner.loadUserRegistry();

  @override
  Future<DeviceRegistry?> loadDeviceRegistry(String userId) => _inner.loadDeviceRegistry(userId);

  @override
  Future<UserRegistry> addUser({required String userId, required String name, required String publicKey, List<String> permissions = const []}) =>
      _inner.addUser(userId: userId, name: name, publicKey: publicKey, permissions: permissions);

  @override
  Future<UserRegistry> revokeUser(String userId) => _inner.revokeUser(userId);

  @override
  Future<UserRegistry> rotateUserKey({required String userId, required String newPublicKey}) => _inner.rotateUserKey(userId: userId, newPublicKey: newPublicKey);

  @override
  Future<DeviceRegistry> revokeDevice(String deviceId) => _inner.revokeDevice(deviceId);
}

final class _TestVaultLifecycle implements StorageVaultLifecycle {
  _TestVaultLifecycle(this.openVault);

  @override
  VaultEntity? openVault;

  final StreamController<VaultEntity> _createdController = StreamController<VaultEntity>.broadcast(sync: true);
  final List<void Function()> _listeners = [];

  @override
  Stream<VaultEntity> get vaultCreated => _createdController.stream;

  void emitCreated(VaultEntity vault) => _createdController.add(vault);

  void setOpenVault(VaultEntity? vault) {
    openVault = vault;
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  @override
  void addVaultListener(void Function() listener) => _listeners.add(listener);

  @override
  void removeVaultListener(void Function() listener) => _listeners.remove(listener);

  Future<void> dispose() => _createdController.close();
}

void main() {
  test('direct writer opens without VaultSystem and saves readable pages', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-direct-writer-');
    final index = IndexSystem(spawnWorkerIsolate: false);
    VaultWriter? writer;
    try {
      final registries = await buildRegistries();
      final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final entity = VaultEntity(id: 'vault-direct', name: 'Direct', rootPath: vault.root.path, createdAt: DateTime.utc(2026));
      writer = await VaultWriter.open(
        vault: entity,
        indexSystem: index,
        registry: StubRegistryService(),
        userService: StubUserService(UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url), registries.ownerKeys.privateKeyBase64Url),
        deviceService: StubDeviceService(DeviceIdentity(uuid: dev1, name: 'Direct Device', createdAt: DateTime.utc(2026), lastHlc: null)),
        trustStore: StubTrustStore(registries.ownerKeys.publicKeyBase64Url),
        crypto: CryptoServiceImpl(),
        idService: IdServiceImpl(),
        clock: _Clock(),
      );

      expect(writer.status.value, VaultRuntimeStatus.ready);
      final created = await writer.createPage(title: 'direct');
      expect(writer.listPages().single.rootProps['title'], 'direct');
      expect(writer.readPage(created.pageId)?.blocks, hasLength(1));
      await writer.close();
      writer = null;
    } finally {
      await writer?.close();
      await index.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('close during a gated in-flight save drains it and rejects queued and later saves', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-writer-close-inflight-');
    final index = IndexSystem(spawnWorkerIsolate: false);
    final gated = _GatedSegmentPublisher();
    VaultWriter? writer;
    try {
      final registries = await buildRegistries();
      final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final entity = VaultEntity(id: 'vault-close', name: 'Close', rootPath: vault.root.path, createdAt: DateTime.utc(2026));
      writer = VaultWriter(
        vaultSystem: FixedVaultLifecycle(entity),
        indexSystem: index,
        registry: StubRegistryService(),
        userService: StubUserService(UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url), registries.ownerKeys.privateKeyBase64Url),
        deviceService: StubDeviceService(DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime.utc(2026), lastHlc: null)),
        trustStore: StubTrustStore(registries.ownerKeys.publicKeyBase64Url),
        crypto: CryptoServiceImpl(),
        idService: IdServiceImpl(),
        hlcService: _Clock(),
        segmentPublisher: gated,
      )..init();
      await writer.ready;
      expect(writer.status.value, VaultRuntimeStatus.ready);

      final store = writer.writerState!;
      final changeEvents = <VaultChangesEvent>[];
      final changesSub = writer.changes.listen(changeEvents.add);

      final saveFuture = writer.createPage(title: 'in-flight');
      await gated.entered.future.timeout(const Duration(seconds: 10));
      expect(store.pendingPublications(), hasLength(1));

      // Queued behind the in-flight save while still bound: never runs after close starts.
      final queuedSaveOutcome = writer.createPage(title: 'queued-behind').then<Object?>((value) => value, onError: (Object error) => error);

      var closeDone = false;
      final closing = writer.close();
      unawaited(closing.then((_) => closeDone = true));
      final closingAgain = writer.dispose();

      // Submitted while close/teardown is underway: refused up front.
      final duringCloseOutcome = writer.createPage(title: 'during-close').then<Object?>((value) => value, onError: (Object error) => error);

      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(closeDone, isFalse, reason: 'close must wait for the in-flight save before finishing');
      expect(writer.writerState, same(store), reason: 'writer state must stay attached while an in-flight save uses it');
      expect(store.ownHead.lastSeq, 1, reason: 'writer state must still be open while the save is gated');
      expect(store.pendingPublications(), hasLength(1));

      gated.release();
      final created = await saveFuture.timeout(const Duration(seconds: 10));
      await Future.wait([closing, closingAgain]).timeout(const Duration(seconds: 10));
      expect(await queuedSaveOutcome, isA<StateError>());
      expect(await duringCloseOutcome, isA<StateError>());
      await changesSub.cancel();

      expect(created.pageId, isNotEmpty);
      expect(writer.isBound, isFalse);
      expect(writer.writerState, isNull);
      expect(writer.listPages(), isEmpty, reason: 'state reset happens after the in-flight save finished, never interleaved with it');
      expect(changeEvents.where((event) => !event.remote), hasLength(1));

      final reopened = WriterStateStore.open(WriterStateStore.stateFilePathFor(vault.root.path));
      try {
        expect(reopened.ownHead.lastSeq, 1, reason: 'neither queued nor close-time save may publish into the closed vault');
        expect(reopened.pendingPublications(), isEmpty, reason: 'the in-flight save reached markComplete before the store closed');
      } finally {
        reopened.close();
      }
      final activeSegment = File(p.join(vault.syncRoot, 'streams', StreamId(userA, dev1).canonical, activeSegmentFileName('seg-0001')));
      expect(await activeSegment.exists(), isTrue);
    } finally {
      gated.release();
      await writer?.close();
      await index.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('a post-open bind failure cleans up and recovery is serialized, memoized and verified', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-writer-bind-failure-');
    final realIndex = IndexSystem(spawnWorkerIsolate: false);
    final index = _ControllableIndex(realIndex)..failLoadCache = true;
    final registry = _AddDeviceRegistry();
    final lifecycle = _TestVaultLifecycle(null);
    VaultWriter? writer;
    try {
      final registries = await buildRegistries();
      final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final entity = VaultEntity(id: 'vault-bind-failure', name: 'BindFailure', rootPath: vault.root.path, createdAt: DateTime.utc(2026));
      lifecycle.openVault = entity;
      final deviceService = StubDeviceService(DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime.utc(2026), lastHlc: null));
      writer = VaultWriter(
        vaultSystem: lifecycle,
        indexSystem: index,
        registry: registry,
        userService: StubUserService(UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url), registries.ownerKeys.privateKeyBase64Url),
        deviceService: deviceService,
        trustStore: StubTrustStore(registries.ownerKeys.publicKeyBase64Url),
        crypto: CryptoServiceImpl(),
        idService: IdServiceImpl(),
        hlcService: _Clock(),
      )..init();
      await writer.ready;

      expect(writer.status.value, VaultRuntimeStatus.error);
      expect(writer.writerState, isNull);
      expect(writer.isBound, isFalse);
      expect(writer.writerStateRecoveryRequired.value, isFalse);
      expect(writer.recoveryError.value, contains('injected merge cache failure'));
      expect(writer.listPages(), isEmpty);

      final statePath = WriterStateStore.stateFilePathFor(vault.root.path);
      final reopened = WriterStateStore.open(statePath);
      expect(reopened.identity.deviceId, dev1);
      reopened.close();

      // External saves in error status are refused before touching the outbox.
      await expectLater(writer.createPage(title: 'in-error'), throwsA(isA<StateError>()));

      // A pre-bind failure must not wipe vault/root context needed for a retry.
      registry.failNextAddDevice = true;
      await expectLater(writer.recoverLostWriterState(), throwsA(isA<StateError>()));
      expect(writer.status.value, VaultRuntimeStatus.error);
      expect(writer.recoveryError.value, contains('injected addDevice failure'));

      // A retry finds the vault again and fails at the injected rebind error (not `no vault is open`).
      // A rebind failure inside recovery must fail the recovery call, not report success.
      await expectLater(writer.recoverLostWriterState(), throwsA(isA<StateError>()));
      expect(writer.status.value, VaultRuntimeStatus.error);
      expect(writer.writerState, isNull);
      expect(writer.isBound, isFalse);
      expect(writer.recoveryError.value, contains('injected merge cache failure'));

      // Two parallel recovery calls share one operation and register one new identity.
      index.failLoadCache = false;
      registry.addDeviceCalls = 0;
      final firstRecovery = writer.recoverLostWriterState();
      final secondRecovery = writer.recoverLostWriterState();
      expect(identical(firstRecovery, secondRecovery), isTrue);
      await Future.wait([firstRecovery, secondRecovery]).timeout(const Duration(seconds: 10));
      expect(registry.addDeviceCalls, 1);

      final newDeviceId = deviceService.currentDevice!.uuid;
      expect(newDeviceId, isNot(dev1));
      expect(writer.status.value, VaultRuntimeStatus.ready, reason: writer.recoveryError.value);
      expect(writer.isBound, isTrue);
      expect(writer.writerState!.identity.deviceId, newDeviceId);
      expect(writer.ownStreamId!.deviceId, newDeviceId);
      expect(writer.writerStateRecoveryRequired.value, isFalse);
      expect(writer.recoveryError.value, isNull);

      // A subsequent ordinary rebind must open existing state, not force-create over it.
      await writer.createPage(title: 'persisted');
      expect(writer.writerState!.ownHead.lastSeq, 1);
      lifecycle.emitCreated(entity);
      await writer.ready.timeout(const Duration(seconds: 10));
      expect(writer.status.value, VaultRuntimeStatus.ready, reason: writer.recoveryError.value);
      expect(writer.writerState!.identity.deviceId, newDeviceId);
      expect(writer.writerState!.ownHead.lastSeq, 1, reason: 'force-create for recovery must not leak into later ordinary binds');
    } finally {
      await writer?.close();
      await lifecycle.dispose();
      await realIndex.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('close/dispose during a gated bind completes ready and never opens or republishes state afterwards', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-writer-close-bind-');
    final realIndex = IndexSystem(spawnWorkerIsolate: false);
    final openEntered = Completer<void>();
    final openGate = Completer<void>();
    final index = _ControllableIndex(realIndex)
      ..openForVaultEntered = openEntered
      ..openForVaultGate = openGate;
    var indexDisposed = false;
    VaultWriter? writer;
    try {
      final registries = await buildRegistries();
      final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final entity = VaultEntity(id: 'vault-close-bind', name: 'CloseBind', rootPath: vault.root.path, createdAt: DateTime.utc(2026));
      final statePath = WriterStateStore.stateFilePathFor(vault.root.path);
      writer = VaultWriter(
        vaultSystem: FixedVaultLifecycle(entity),
        indexSystem: index,
        registry: StubRegistryService(),
        userService: StubUserService(UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url), registries.ownerKeys.privateKeyBase64Url),
        deviceService: StubDeviceService(DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime.utc(2026), lastHlc: null)),
        trustStore: StubTrustStore(registries.ownerKeys.publicKeyBase64Url),
        crypto: CryptoServiceImpl(),
        idService: IdServiceImpl(),
        hlcService: _Clock(),
      )..init();
      final initialReady = writer.ready;
      var readyCompleted = false;
      unawaited(initialReady.then((_) => readyCompleted = true));

      await openEntered.future.timeout(const Duration(seconds: 10));
      expect(writer.status.value, VaultRuntimeStatus.initializing);
      expect(writer.writerState, isNull);

      var changeEvents = 0;
      var roundsDone = false;
      final changesSub = writer.changes.listen((_) => changeEvents++, onDone: () => roundsDone = true);
      var closeDone = false;
      final closing = writer.close();
      unawaited(closing.then((_) => closeDone = true));
      final closingAgain = writer.dispose();

      await initialReady.timeout(const Duration(seconds: 2));
      expect(readyCompleted, isTrue, reason: 'ready completer must complete on dispose even while bind is still gated');
      await writer.ready.timeout(const Duration(seconds: 2));

      openGate.complete();
      await Future.wait([closing, closingAgain]).timeout(const Duration(seconds: 10));
      expect(closeDone, isTrue);
      expect(roundsDone, isTrue);
      await changesSub.cancel();

      expect(writer.isBound, isFalse);
      expect(writer.writerState, isNull);
      expect(await File(statePath).exists(), isFalse, reason: 'aborted bind must not create or open writer state after close');
      final statusAfterClose = writer.status.value;
      expect(statusAfterClose, isNot(VaultRuntimeStatus.ready));
      expect(statusAfterClose, isNot(VaultRuntimeStatus.error));

      expect(await writer.runSyncRound(), isNull);
      await expectLater(writer.createPage(title: 'after-close'), throwsA(isA<StateError>()));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(writer.status.value, statusAfterClose, reason: 'no status writes may land after dispose finished');
      expect(changeEvents, 0);
      expect(writer.writerState, isNull);

      await realIndex.dispose();
      indexDisposed = true;
      await temp.delete(recursive: true);
      expect(await temp.exists(), isFalse, reason: 'no leaked database handles may block temp dir deletion');
    } finally {
      if (!openGate.isCompleted) openGate.complete();
      await writer?.close();
      if (!indexDisposed) await realIndex.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('close A then reopen A while unbind drain is blocked stays ready and bound to A', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-writer-close-reopen-');
    final index = IndexSystem(spawnWorkerIsolate: false);
    final gated = _GatedSegmentPublisher();
    VaultWriter? writer;
    final lifecycle = _TestVaultLifecycle(null);
    try {
      final registries = await buildRegistries();
      final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final entity = VaultEntity(id: 'vault-reopen', name: 'Reopen', rootPath: vault.root.path, createdAt: DateTime.utc(2026));
      lifecycle.openVault = entity;
      writer = VaultWriter(
        vaultSystem: lifecycle,
        indexSystem: index,
        registry: StubRegistryService(),
        userService: StubUserService(UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url), registries.ownerKeys.privateKeyBase64Url),
        deviceService: StubDeviceService(DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime.utc(2026), lastHlc: null)),
        trustStore: StubTrustStore(registries.ownerKeys.publicKeyBase64Url),
        crypto: CryptoServiceImpl(),
        idService: IdServiceImpl(),
        hlcService: _Clock(),
        segmentPublisher: gated,
      )..init();
      await writer.ready;
      expect(writer.status.value, VaultRuntimeStatus.ready);
      final store = writer.writerState!;

      final saveFuture = writer.createPage(title: 'survives-reopen');
      await gated.entered.future.timeout(const Duration(seconds: 10));

      lifecycle.setOpenVault(null);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(writer.writerState, same(store), reason: 'unbind is blocked in mutation drain while the save holds the gate');

      lifecycle.setOpenVault(entity);
      final reopenReady = writer.ready;
      var reopenCompleted = false;
      unawaited(reopenReady.then((_) => reopenCompleted = true));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(reopenCompleted, isFalse, reason: 'reopen of the still-open vault must queue a real bind, not reuse a completed ready future');

      gated.release();
      final created = await saveFuture.timeout(const Duration(seconds: 10));
      await reopenReady.timeout(const Duration(seconds: 10));

      expect(created.pageId, isNotEmpty);
      expect(writer.status.value, VaultRuntimeStatus.ready, reason: writer.recoveryError.value);
      expect(writer.isBound, isTrue);
      expect(writer.writerState, isNot(same(store)));
      expect(writer.writerState!.pendingPublications(), isEmpty);
      expect(writer.listPages().map((page) => page.rootProps['title']), contains('survives-reopen'));
    } finally {
      gated.release();
      await writer?.close();
      await lifecycle.dispose();
      await index.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('recovery A immediately superseded by bind B leaves B bound and completes all completers', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-writer-recovery-switch-');
    final realIndex = IndexSystem(spawnWorkerIsolate: false);
    final index = _ControllableIndex(realIndex)..failLoadCache = true;
    final registry = _AddDeviceRegistry();
    final lifecycle = _TestVaultLifecycle(null);
    VaultWriter? writer;
    try {
      final registries = await buildRegistries();
      final vaultA = await createVault(temp, 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final vaultB = await createVault(temp, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      final entityA = VaultEntity(id: 'vault-a', name: 'A', rootPath: vaultA.root.path, createdAt: DateTime.utc(2026));
      final entityB = VaultEntity(id: 'vault-b', name: 'B', rootPath: vaultB.root.path, createdAt: DateTime.utc(2026));
      lifecycle.openVault = entityA;
      final deviceService = StubDeviceService(DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime.utc(2026), lastHlc: null));
      writer = VaultWriter(
        vaultSystem: lifecycle,
        indexSystem: index,
        registry: registry,
        userService: StubUserService(UserIdentity(userId: userA, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url), registries.ownerKeys.privateKeyBase64Url),
        deviceService: deviceService,
        trustStore: StubTrustStore(registries.ownerKeys.publicKeyBase64Url),
        crypto: CryptoServiceImpl(),
        idService: IdServiceImpl(),
        hlcService: _Clock(),
      )..init();
      await writer.ready;
      expect(writer.status.value, VaultRuntimeStatus.error);

      // Recovery would succeed if allowed to run; B is requested synchronously before its queued turn.
      index.failLoadCache = false;
      final recoveryFuture = writer.recoverLostWriterState();
      final recoveryReady = writer.ready;
      lifecycle.setOpenVault(entityB);
      final bReady = writer.ready;
      expect(identical(bReady, recoveryReady), isFalse);

      await Future.wait([recoveryFuture, recoveryReady, bReady]).timeout(const Duration(seconds: 10));

      expect(registry.addDeviceCalls, 0, reason: 'a recovery superseded before its turn must not register a new device');
      expect(deviceService.currentDevice!.uuid, dev1, reason: 'a superseded recovery must not reset device identity');
      expect(writer.status.value, VaultRuntimeStatus.ready, reason: writer.recoveryError.value);
      expect(writer.isBound, isTrue);
      expect(p.normalize(writer.writerState!.path), p.normalize(WriterStateStore.stateFilePathFor(vaultB.root.path)), reason: 'writer must end up bound to B');

      final statePathA = WriterStateStore.stateFilePathFor(vaultA.root.path);
      final storeA = WriterStateStore.open(statePathA);
      expect(storeA.identity.deviceId, dev1, reason: 'recovery did not delete or recreate A state');
      storeA.close();

      await writer.createPage(title: 'on-b');
      expect(writer.listPages().map((page) => page.rootProps['title']), contains('on-b'));
    } finally {
      await writer?.close();
      await lifecycle.dispose();
      await realIndex.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });
}
