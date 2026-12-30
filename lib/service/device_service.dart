// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../entity/device/device_identity.dart';
import 'file_system_port.dart';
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
  final Logger _log = Logger('DeviceService');
  DeviceIdentity? _currentDevice;
  String? _currentDevicePath;
  Future<void> _mutationChain = Future.value();

  /// Devices have no independent authorization keys (openspec/reference/sync-security-v3.md §2):
  /// `ensureDevice` neither generates a key pair nor stores device key
  /// material, so the service needs only the filesystem and the id generator.
  DeviceServiceImpl(this._fileSystem, this._idService);

  @override
  DeviceIdentity? get currentDevice => _currentDevice;

  @override
  Future<DeviceIdentity> ensureDevice(String vaultRootPath, String vaultId) {
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    return _synchronized(() async {
      final cached = _currentDevice;
      if (cached != null && _currentDevicePath == devicePath) return cached;
      if (await _fileSystem.fileExists(devicePath)) {
        final content = await _fileSystem.readFile(devicePath);
        final device = DeviceIdentity.fromJson(jsonDecode(content) as Map<String, dynamic>);
        _currentDevice = device;
        _currentDevicePath = devicePath;
      } else {
        // deviceId + metadata only (§2): no key pair is generated and no device
        // key material is written anywhere.
        final device = DeviceIdentity(uuid: _idService.generateId(), name: 'Default Device', createdAt: DateTime.now(), lastHlc: null);
        await _writeAtomic(devicePath, device);
        _currentDevice = device;
        _currentDevicePath = devicePath;
      }
      return _currentDevice!;
    });
  }

  @override
  Future<DeviceIdentity> resetDeviceIdentity(String vaultRootPath, String newUuid, String name) {
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    return _synchronized(() async {
      final device = DeviceIdentity(uuid: newUuid, name: name, createdAt: DateTime.now(), lastHlc: null);
      await _writeAtomic(devicePath, device);
      _currentDevice = device;
      _currentDevicePath = devicePath;
      return device;
    });
  }

  @override
  Future<void> updateLastHlc(String vaultRootPath, String hlcKey) {
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    final expected = _currentDevice;
    if (expected == null || _currentDevicePath != devicePath) return Future.value();
    return _synchronized(() async {
      final current = _currentDevice;
      if (current == null || _currentDevicePath != devicePath || current.uuid != expected.uuid) return;
      final updated = current.withLastHlc(hlcKey);
      await _writeAtomic(devicePath, updated);
      if (_currentDevicePath == devicePath && _currentDevice?.uuid == updated.uuid) {
        _currentDevice = updated;
      }
    });
  }

  @override
  Future<DeviceIdentity> renameDevice(String vaultRootPath, String newName) {
    final device = _currentDevice;
    if (device == null) {
      return Future.error(StateError('no local device to rename (call ensureDevice first)'));
    }
    final devicePath = p.join(vaultRootPath, '.noetec', 'device.json');
    return _synchronized(() async {
      final current = _currentDevice;
      if (current == null || _currentDevicePath != devicePath || current.uuid != device.uuid) {
        throw StateError('the local device changed before it could be renamed');
      }
      final renamed = current.withName(newName);
      await _writeAtomic(devicePath, renamed);
      if (_currentDevicePath == devicePath && _currentDevice?.uuid == renamed.uuid) {
        _currentDevice = renamed;
      }
      return renamed;
    });
  }

  @override
  void clear() {
    _currentDevice = null;
    _currentDevicePath = null;
  }

  Future<T> _synchronized<T>(Future<T> Function() action) {
    final result = _mutationChain.then((_) => action());
    _mutationChain = result.then((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _writeAtomic(String devicePath, DeviceIdentity device) async {
    final tmpPath = '$devicePath.tmp';
    await _fileSystem.writeFile(tmpPath, jsonEncode(device.toJson()));
    try {
      await _fileSystem.renameFileOrDirectory(tmpPath, devicePath);
    } on Object catch (error) {
      _log.warning('Failed to publish device file $devicePath', error);
      try {
        if (await _fileSystem.fileExists(tmpPath)) {
          await _fileSystem.deleteFile(tmpPath);
        }
      } on Object catch (cleanupError) {
        _log.warning('Failed to remove temporary device file $tmpPath', cleanupError);
      }
      rethrow;
    }
  }
}
