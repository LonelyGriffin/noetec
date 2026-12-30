// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';

import 'package:command_it/command_it.dart';
import 'package:logging/logging.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/storage_engine/storage_ports.dart';
import 'package:noetec/systems/vault/closing_event.dart';
import 'package:noetec/systems/vault/recent_vaults_store.dart';
import 'package:path/path.dart' as p;

class VaultAlreadyExistsException implements Exception {
  VaultAlreadyExistsException(this.path);

  final String path;

  @override
  String toString() => 'VaultAlreadyExistsException: vault already exists at $path';
}

class DirectoryAlreadyExistsException implements Exception {
  DirectoryAlreadyExistsException(this.existingPath);

  final String existingPath;

  @override
  String toString() => 'DirectoryAlreadyExistsException: directory already exists at $existingPath';
}

class InvalidVaultException implements Exception {
  InvalidVaultException(this.path);

  final String path;

  @override
  String toString() => 'InvalidVaultException: no valid vault found at $path';
}

class VaultSystem implements StorageVaultLifecycle {
  VaultSystem(this._fileSystem, this._recentVaultsStore, this._ids, this._deviceService, {required this.onVaultCreated});

  final IFileSystemService _fileSystem;
  final IRecentVaultsStore _recentVaultsStore;
  final IIdService _ids;
  final IDeviceService _deviceService;

  final Logger _log = Logger('VaultSystem');

  final currentVault = CustomValueNotifier<VaultEntity?>(null);

  @override
  VaultEntity? get openVault => currentVault.value;

  @override
  void addVaultListener(void Function() listener) => currentVault.addListener(listener);

  @override
  void removeVaultListener(void Function() listener) => currentVault.removeListener(listener);
  final recentVaults = ListNotifier<VaultEntity>();

  final StreamController<ClosingEvent> _closingController = StreamController<ClosingEvent>.broadcast(sync: true);
  Stream<ClosingEvent> get closing => _closingController.stream;

  final StreamController<VaultEntity> _vaultCreatedController = StreamController<VaultEntity>.broadcast();
  @override
  Stream<VaultEntity> get vaultCreated => _vaultCreatedController.stream;

  /// Owner bootstrap, invoked at the end of vault creation after the new vault
  /// is open on disk (openspec/reference/sync-security-v3.md §3.1: vault creation establishes the
  /// owner user, its vault-specific key, and the owner's initial active device
  /// as signed bootstrap state). Awaited before the vault is announced as
  /// created: a vault without an established owner is not usable, so a
  /// bootstrap failure fails the whole creation command (see
  /// [_createVault]'s compensation boundary).
  ///
  /// Mandatory (not a nullable mutable hook): production must not be able to
  /// skip the bootstrap. It is wired from the composition root
  /// (`configure_di`) with a lazy closure over the onboarding service —
  /// injecting [IOnboardingService] here directly would create a
  /// VaultSystem ↔ OnboardingService dependency cycle; the closure breaks it
  /// by resolving onboarding only when a vault is actually created. Unit
  /// tests pass an explicit no-op callback.
  final Future<void> Function(VaultEntity vault) onVaultCreated;

  late final createVaultCommand = Command.createAsync<({String parentPath, String vaultName}), VaultEntity?>(_createVault, initialValue: null, debugName: 'createVault');

  late final openVaultCommand = Command.createAsync<String, VaultEntity?>(_openVault, initialValue: null, debugName: 'openVault');

  late final closeVaultCommand = Command.createAsyncNoParamNoResult(_closeVault, debugName: 'closeVault');

  Future<void> init() async {
    final vaults = await _recentVaultsStore.loadRecentVaults();
    recentVaults
      ..clear()
      ..addAll(vaults);
  }

  Future<VaultEntity?> _createVault(({String parentPath, String vaultName}) params) async {
    final directoryPath = p.join(params.parentPath, params.vaultName);

    if (await _fileSystem.directoryExists(directoryPath)) {
      throw DirectoryAlreadyExistsException(directoryPath);
    }

    // Snapshot in-memory state so a failed creation can be rolled back: the
    // notifiers must never keep pointing at the removed partial vault.
    final previousVault = currentVault.value;
    final previousDevice = _deviceService.currentDevice;

    final VaultEntity vault;
    try {
      vault = await _createVaultUpToBootstrap(params, directoryPath);
    } catch (_) {
      if (currentVault.value != previousVault) {
        currentVault.value = previousVault;
      }

      // Roll back the device only if this call replaced it. Restoring a
      // previous device re-reads its vault's existing device.json (no writes);
      // with no previous device, clear() is enough. A restore failure must not
      // mask the creation error nor skip the directory cleanup below.
      try {
        final currentDevice = _deviceService.currentDevice;
        if (previousDevice == null) {
          if (currentDevice != null) {
            _deviceService.clear();
          }
        } else if (currentDevice == null || currentDevice.uuid != previousDevice.uuid) {
          final vault = currentVault.value;
          if (vault != null) {
            await _deviceService.ensureDevice(vault.rootPath, vault.id);
          }
        }
      } catch (restoreError, restoreStackTrace) {
        _log.warning('Failed to restore device state after vault creation error at $directoryPath', restoreError, restoreStackTrace);
      }

      // Creation failed partway: remove only the directory this call created
      // so a retry does not trip over a partial vault. The pre-existence
      // check above guarantees the directory did not exist before this call.
      try {
        if (await _fileSystem.directoryExists(directoryPath)) {
          await _fileSystem.deleteDirectory(directoryPath);
        }
      } catch (cleanupError, cleanupStackTrace) {
        _log.warning('Failed to clean up partial vault directory $directoryPath after creation error', cleanupError, cleanupStackTrace);
      }
      rethrow;
    }

    // Compensation boundary: the vault on disk, the device identity, and the
    // owner bootstrap are complete — the vault is valid and must not be
    // destroyed on a bookkeeping failure. Errors from recents sync still
    // fail the command (the IO error is not hidden), but leave the vault,
    // notifiers, and on-disk state untouched.
    await _recentVaultsStore.addToRecent(vault);
    unawaited(_syncRecentVaults());

    _vaultCreatedController.add(vault);

    return vault;
  }

  /// Builds the vault up to and including the owner bootstrap, returning the
  /// established vault. Everything here is inside the compensation boundary of
  /// [_createVault]: a failure triggers rollback of the partial directory and
  /// the in-memory state. Once this returns, the vault is valid and
  /// post-bootstrap failures must not roll anything back.
  Future<VaultEntity> _createVaultUpToBootstrap(({String parentPath, String vaultName}) params, String directoryPath) async {
    final noetecDir = p.join(directoryPath, '.noetec');
    await _fileSystem.createDirectory(noetecDir);
    // Shared sync layout (decisions-rationale.md §Journal-only storage and modular monolith): only `.sync` is shared. The welcome page
    // arrives later as a signed journal transaction after the owner bootstrap
    // (sync v3 runtime bind).
    await _fileSystem.createDirectory(p.join(directoryPath, '.sync', 'streams'));
    await _fileSystem.createDirectory(p.join(directoryPath, '.sync', 'blobs', 'sha256'));

    final vault = VaultEntity(id: _ids.generateId(), name: params.vaultName, rootPath: directoryPath, createdAt: DateTime.now());

    await _deviceService.ensureDevice(directoryPath, vault.id);

    final vaultFile = p.join(noetecDir, 'vault.json');
    final content = json.encode(vault.toMap());
    await _fileSystem.writeFile(vaultFile, content);

    currentVault.value = vault;

    // Establish the owner before the vault is announced as created
    // (openspec/reference/sync-security-v3.md §3.1): a vault without an established owner is not
    // usable. A bootstrap failure fails the whole creation command. The
    // welcome page is created by the sync v3 runtime after this bootstrap,
    // through the journal.
    await onVaultCreated(vault);

    return vault;
  }

  Future<VaultEntity?> _openVault(String directoryPath) async {
    final vaultFile = p.join(directoryPath, '.noetec', 'vault.json');

    if (!await _fileSystem.fileExists(vaultFile)) {
      throw InvalidVaultException(directoryPath);
    }

    final content = await _fileSystem.readFile(vaultFile);
    late final VaultEntity vault;
    try {
      final data = json.decode(content);
      if (data is! Map<String, dynamic> || data['id'] is! String || data['name'] is! String || data['rootPath'] is! String || data['createdAt'] is! String) {
        throw InvalidVaultException(directoryPath);
      }
      final parsed = VaultEntity.fromMap(data);
      vault = parsed.relocate(directoryPath);
    } on FormatException {
      throw InvalidVaultException(directoryPath);
    }

    // The sync v3 shared layout may be missing in a vault whose external
    // sync has not delivered it yet; the local directories are created (they
    // are also the publish targets of this device).
    await _fileSystem.createDirectory(p.join(directoryPath, '.sync', 'streams'));
    await _fileSystem.createDirectory(p.join(directoryPath, '.sync', 'blobs', 'sha256'));

    await _deviceService.ensureDevice(directoryPath, vault.id);

    currentVault.value = vault;
    await _recentVaultsStore.addToRecent(vault);
    unawaited(_syncRecentVaults());

    return vault;
  }

  Future<void> _closeVault() async {
    final event = ClosingEvent();
    Object? closeError;
    StackTrace? closeStackTrace;
    try {
      _closingController.add(event);
    } on Object catch (error, stackTrace) {
      closeError = error;
      closeStackTrace = stackTrace;
    }
    try {
      await event.waitAll();
    } on Object catch (error, stackTrace) {
      closeError ??= error;
      closeStackTrace ??= stackTrace;
    } finally {
      currentVault.value = null;
      _deviceService.clear();
    }
    if (closeError != null) {
      Error.throwWithStackTrace(closeError, closeStackTrace!);
    }
  }

  Future<void> _syncRecentVaults() async {
    try {
      final vaults = await _recentVaultsStore.loadRecentVaults();
      recentVaults
        ..clear()
        ..addAll(vaults);
    } on Object catch (error, stackTrace) {
      _log.warning('Failed to reload recent vaults', error, stackTrace);
    }
  }

  void dispose() {
    currentVault.dispose();
    recentVaults.dispose();
    createVaultCommand.dispose();
    openVaultCommand.dispose();
    closeVaultCommand.dispose();
    _closingController.close();
    _vaultCreatedController.close();
  }
}
