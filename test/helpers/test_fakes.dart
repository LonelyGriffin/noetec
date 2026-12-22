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
import 'package:noetec/systems/vault/recent_vaults_store.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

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

/// In-memory [IFileSystemService] resolving native paths with [p.Context]
/// (host-native by default; pass [p.windows] or [p.posix] in focused tests).
/// Keys are normalized at entry so `p.join` output and mixed-separator
/// spellings of the same native path address the same entry, without
/// rewriting separator semantics of the target platform.
///
/// Keys remain case-sensitive even under [p.windows] (matching
/// `package:path` equality and case-sensitive Windows directories such as
/// Dev Drive / WSL folders); callers and `files`/`dirs` fixtures must use
/// consistent casing. Like `FileSystemServiceImpl`, [writeFile] requires an
/// existing parent directory, and renaming a directory into itself throws
/// [FileSystemException].
class FakeFileSystemService implements IFileSystemService {
  FakeFileSystemService({p.Context? context}) : _context = context ?? p.context;

  final p.Context _context;
  final Map<String, String> files = {};
  final Set<String> dirs = {};

  String _key(String path) => _context.normalize(path);

  String _rebase(String parent, String newParent, String child) => _context.join(newParent, _context.relative(child, from: parent));

  @override
  Future<bool> fileExists(String path) async => files.containsKey(_key(path));

  @override
  Future<String> readFile(String path) async {
    // Production semantics (File.readAsString, FileSystemServiceImpl): a
    // missing file THROWS FileSystemException — it does not read as empty.
    // Callers that tolerate absence check fileExists first; tests must do the same.
    final content = files[_key(path)];
    if (content == null) {
      throw FileSystemException('Cannot read missing file', path);
    }
    return content;
  }

  @override
  Future<void> writeFile(String path, String content) async {
    final key = _key(path);
    final parent = _context.dirname(key);
    if (parent != '.' && parent != _context.rootPrefix(parent) && !dirs.contains(parent)) {
      throw FileSystemException('Cannot write file in a non-existent directory', path);
    }
    files[key] = content;
  }

  @override
  Future<void> deleteFile(String path) async {
    if (files.remove(_key(path)) == null) {
      throw FileSystemException('Cannot delete a non-existent file', path);
    }
  }

  @override
  Future<void> deleteDirectory(String path) async {
    final key = _key(path);
    if (!dirs.remove(key)) {
      throw FileSystemException('Cannot delete a non-existent directory', path);
    }
    dirs.removeWhere((dir) => _context.isWithin(key, dir));
    files.removeWhere((file, _) => _context.isWithin(key, file));
  }

  @override
  Future<bool> directoryExists(String path) async => dirs.contains(_key(path));

  @override
  Future<void> createDirectory(String path) async {
    var current = _key(path);
    while (true) {
      if (current != '.') dirs.add(current);
      final parent = _context.dirname(current);
      if (parent == current) break;
      current = parent;
    }
  }

  @override
  Future<String?> pickDirectory() async => null;

  @override
  Future<List<FileEntry>> listDirectory(String path) async {
    final key = _key(path);
    if (!dirs.contains(key)) return const [];
    final entries = <FileEntry>[];
    for (final dir in dirs) {
      if (dir != key && _context.dirname(dir) == key) {
        entries.add(FileEntry(name: _context.basename(dir), path: dir, isDirectory: true));
      }
    }
    for (final file in files.keys) {
      if (_context.dirname(file) == key) {
        entries.add(FileEntry(name: _context.basename(file), path: file, isDirectory: false, lastModified: DateTime.now()));
      }
    }
    return entries;
  }

  @override
  Future<void> renameFileOrDirectory(String oldPath, String newPath) async {
    final from = _key(oldPath);
    final to = _key(newPath);
    if (_context.isWithin(from, to)) {
      throw FileSystemException('Cannot rename a directory into itself', oldPath);
    }
    if (files.containsKey(from)) {
      files[to] = files.remove(from)!;
      return;
    }
    if (dirs.remove(from)) {
      dirs.add(to);
      final movedDirs = dirs.where((dir) => _context.isWithin(from, dir)).toList();
      for (final dir in movedDirs) {
        dirs.remove(dir);
        dirs.add(_rebase(from, to, dir));
      }
      final movedFiles = files.keys.where((file) => _context.isWithin(from, file)).toList();
      for (final file in movedFiles) {
        final content = files.remove(file)!;
        files[_rebase(from, to, file)] = content;
      }
      return;
    }
    throw FileSystemException('Cannot rename a non-existent file or directory', oldPath);
  }
}

class FakeRecentVaultsStore implements IRecentVaultsStore {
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
  IRecentVaultsStore? repository,
  IIdService? idService,
  IDeviceService? deviceService,
  Future<void> Function(VaultEntity vault)? onVaultCreated,
}) {
  return VaultSystem(
    fileSystem ?? FakeFileSystemService(),
    repository ?? FakeRecentVaultsStore(),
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
