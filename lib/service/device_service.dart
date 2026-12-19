// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:path/path.dart' as p;

import '../entity/device/device_identity.dart';
import 'file_system_service.dart';
import 'id_service.dart';

abstract interface class IDeviceService {
  DeviceIdentity? get currentDevice;
  Future<DeviceIdentity> ensureDevice(String vaultRootPath, String vaultId);

  /// Replaces the local device identity with a NEW uuid (a new deviceId for a
  /// new sync stream — §10 writer-state recovery) and rewrites
  /// `.noetec/device.json`. This is the explicit recovery path only; it never
  /// runs as part of ordinary vault opening.
  Future<DeviceIdentity> resetDeviceIdentity(String vaultRootPath, String newUuid, String name);

  /// Renames the local device in `.noetec/device.json` and updates the
  /// in-memory [currentDevice]. The device's `lastHlc` is preserved.
  ///
  /// The display name is a local label only (it does not rebind the device
  /// record in the synced registry — renaming the device in the
  /// `devices/<userId>.json` registry is a separate registry operation).
  Future<DeviceIdentity> renameDevice(String vaultRootPath, String newName);
  Future<void> updateLastHlc(String vaultRootPath, String hlcKey);
  void clear();
}

class DeviceServiceImpl implements IDeviceService {
  final IFileSystemService _fileSystem;
  final IIdService _idService;
  DeviceIdentity? _currentDevice;

  /// Devices have no independent authorization keys (sync-security-v2 §2):
  /// `ensureDevice` neither generates a key pair nor stores device key
  /// material, so the service needs only the filesystem and the id generator.
  DeviceServiceImpl(this._fileSystem, this._idService);

  @override
  DeviceIdentity? get currentDevice => _currentDevice;

  @override
  Future<DeviceIdentity> ensureDevice(String vaultRootPath, String vaultId) async {
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    if (await _fileSystem.fileExists(devicePath)) {
      final content = await _fileSystem.readFile(devicePath);
      _currentDevice = DeviceIdentity.fromJson(jsonDecode(content) as Map<String, dynamic>);
    } else {
      // deviceId + metadata only (§2): no key pair is generated and no device
      // key material is written anywhere.
      _currentDevice = DeviceIdentity(uuid: _idService.generateId(), name: 'Default Device', createdAt: DateTime.now(), lastHlc: null);
      await _fileSystem.writeFile(devicePath, jsonEncode(_currentDevice!.toJson()));
    }
    return _currentDevice!;
  }

  @override
  Future<DeviceIdentity> resetDeviceIdentity(String vaultRootPath, String newUuid, String name) async {
    _currentDevice = DeviceIdentity(uuid: newUuid, name: name, createdAt: DateTime.now(), lastHlc: null);
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    await _fileSystem.writeFile(devicePath, jsonEncode(_currentDevice!.toJson()));
    return _currentDevice!;
  }

  @override
  Future<void> updateLastHlc(String vaultRootPath, String hlcKey) async {
    if (_currentDevice == null) return;
    _currentDevice = _currentDevice!.withLastHlc(hlcKey);
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    await _fileSystem.writeFile(devicePath, jsonEncode(_currentDevice!.toJson()));
  }

  @override
  Future<DeviceIdentity> renameDevice(String vaultRootPath, String newName) async {
    final device = _currentDevice;
    if (device == null) {
      throw StateError('no local device to rename (call ensureDevice first)');
    }
    final renamed = device.withName(newName);
    _currentDevice = renamed;
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    await _fileSystem.writeFile(devicePath, jsonEncode(renamed.toJson()));
    return renamed;
  }

  @override
  void clear() {
    _currentDevice = null;
  }
}
