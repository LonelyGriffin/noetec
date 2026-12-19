// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:io';

import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/vault/vault_repository.dart';
import 'package:noetec/systems/vault/vault_system.dart';

import 'in_memory_secure_key_store.dart';
import 'security_fixtures.dart' show canonicalUuid;

export 'in_memory_secure_key_store.dart' show InMemorySecureKeyStore;

/// Backwards-compatible name for [InMemorySecureKeyStore]: the single
/// in-memory [ISecureKeyStore] fake (production slot layout, fault
/// injection) used by the device-, user-, onboarding-, and sync tests.
typedef FakeSecureKeyStore = InMemorySecureKeyStore;

class FakeIdService implements IIdService {
  int _counter = 0;
  @override
  String generateId() => 'test-id-${_counter++}';
}

class FakeFileSystemService implements IFileSystemService {
  final Map<String, String> files = {};
  final Set<String> dirs = {};

  @override
  Future<bool> fileExists(String path) async => files.containsKey(path);

  @override
  Future<String> readFile(String path) async {
    // Production semantics (File.readAsString, FileSystemServiceImpl): a
    // missing file THROWS FileSystemException — it does not read as empty.
    // Callers that tolerate absence check fileExists first; tests must do the same.
    final content = files[path];
    if (content == null) {
      throw FileSystemException('Cannot read missing file', path);
    }
    return content;
  }

  @override
  Future<void> writeFile(String path, String content) async => files[path] = content;
  @override
  Future<void> appendToFile(String path, String content) async => files[path] = (files[path] ?? '') + content;
  @override
  Future<void> deleteFile(String path) async => files.remove(path);
  @override
  Future<void> deleteDirectory(String path) async {
    dirs.remove(path);
    dirs.removeWhere((dir) => dir.startsWith('$path/') || dir.startsWith(r'$path\'));
    files.removeWhere((key, _) => key.startsWith('$path/') || key.startsWith(r'$path\'));
  }

  @override
  Future<bool> directoryExists(String path) async => dirs.contains(path);
  @override
  Future<void> createDirectory(String path) async => dirs.add(path);
  @override
  Future<String?> pickDirectory() async => null;
  @override
  Future<List<FileEntry>> listDirectory(String path) async => [];
  @override
  Future<void> renameFileOrDirectory(String oldPath, String newPath) async {
    if (files.remove(oldPath) case final content?) {
      files[newPath] = content;
      return;
    }
    if (dirs.remove(oldPath)) {
      dirs.add(newPath);
      final prefix = '$oldPath/';
      for (final dir in dirs.toList()) {
        if (dir.startsWith(prefix)) {
          dirs.remove(dir);
          dirs.add(newPath + dir.substring(oldPath.length));
        }
      }
      for (final key in files.keys.toList()) {
        if (key.startsWith(prefix)) {
          final content = files.remove(key)!;
          files[newPath + key.substring(oldPath.length)] = content;
        }
      }
    }
  }

  @override
  Stream<FileEntry> watchDirectory(String path, {Duration pollInterval = const Duration(seconds: 5)}) => const Stream.empty();
}

class FakeVaultRepository implements IVaultRepository {
  @override
  Future<List<VaultEntity>> loadRecentVaults() async => [];
  @override
  Future<void> saveRecentVaults(List<VaultEntity> vaults) async {}
  @override
  Future<void> addToRecent(VaultEntity vault) async {}
  @override
  Future<void> removeFromRecent(String vaultId) async {}
}

class FakeDeviceService implements IDeviceService {
  DeviceIdentity? _device;

  void setDevice(DeviceIdentity? device) => _device = device;

  @override
  DeviceIdentity? get currentDevice => _device;

  @override
  Future<DeviceIdentity> ensureDevice(String vaultRootPath, String vaultId) async {
    _device ??= DeviceIdentity(uuid: 'test-device-uuid', name: 'Test Device', createdAt: DateTime.now(), lastHlc: null);
    return _device!;
  }

  @override
  Future<DeviceIdentity> resetDeviceIdentity(String vaultRootPath, String newUuid, String name) async {
    _device = DeviceIdentity(uuid: newUuid, name: name, createdAt: DateTime.now(), lastHlc: null);
    return _device!;
  }

  @override
  Future<void> updateLastHlc(String vaultRootPath, String hlcKey) async {
    if (_device != null) {
      _device = _device!.withLastHlc(hlcKey);
    }
  }

  @override
  Future<DeviceIdentity> renameDevice(String vaultRootPath, String newName) async {
    final d = _device;
    if (d == null) throw StateError('no device');
    _device = d.withName(newName);
    return _device!;
  }

  @override
  void clear() => _device = null;
}

/// Creates a [VaultSystem] with fake defaults. [onVaultCreated] defaults to
/// an explicit no-op: the owner bootstrap is mandatory in production, and
/// tests opt into it (or into a failing bootstrap) explicitly.
VaultSystem createTestVaultSystem({
  IFileSystemService? fileSystem,
  IVaultRepository? repository,
  IIdService? idService,
  IDeviceService? deviceService,
  Future<void> Function(VaultEntity vault)? onVaultCreated,
}) {
  return VaultSystem(
    fileSystem ?? FakeFileSystemService(),
    repository ?? FakeVaultRepository(),
    idService ?? FakeIdService(),
    deviceService ?? FakeDeviceService(),
    onVaultCreated: onVaultCreated ?? (_) async {},
  );
}

/// Deterministic [IIdService] emitting canonical lowercase UUIDs, for tests
/// that build wire fields or file names requiring the contract's UUID form
/// (contract §4.1).
///
/// [FakeIdService] keeps returning `test-id-N`; use this one where a UUID is
/// required.
class FakeUuidIdService implements IIdService {
  FakeUuidIdService({int start = 0}) : _next = start;

  int _next;

  @override
  String generateId() => canonicalUuid(_next++);
}
