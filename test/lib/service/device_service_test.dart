// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:path/path.dart' as p;

import '../../helpers/test_fakes.dart';

class _ControlledFileSystem implements IFileSystemService {
  final Map<String, String> files = {};
  final List<String> writtenPaths = [];
  Completer<void>? renameGate;

  @override
  Future<bool> directoryExists(String path) async => true;
  @override
  Future<void> createDirectory(String path) async {}
  @override
  Future<String> readFile(String path) async => files[path] ?? (throw FileSystemException('missing', path));

  @override
  Future<void> writeFile(String path, String content) async {
    writtenPaths.add(path);
    files[path] = content;
  }

  @override
  Future<bool> fileExists(String path) async => files.containsKey(path);
  @override
  Future<String?> pickDirectory() async => null;
  @override
  Future<List<FileEntry>> listDirectory(String path) async => const [];
  @override
  Future<void> deleteFile(String path) async => files.remove(path);
  @override
  Future<void> deleteDirectory(String path) async {}

  bool gateOnlyVaultA = false;
  Error? renameFailure;

  @override
  Future<void> renameFileOrDirectory(String oldPath, String newPath) async {
    final gate = gateOnlyVaultA && !oldPath.contains('vault-a') ? null : renameGate;
    if (gate != null) await gate.future;
    final failure = renameFailure;
    if (failure != null) throw failure;
    final content = files.remove(oldPath);
    if (content != null) files[newPath] = content;
  }
}

void main() {
  group('DeviceServiceImpl —', () {
    test('writes device.json atomically through tmp+rename', () async {
      final fs = _ControlledFileSystem();
      final service = DeviceServiceImpl(fs, FakeIdService());
      final device = await service.ensureDevice('/vault', 'v1');

      expect(fs.writtenPaths, [p.join('/vault', '.noetec', 'device.json.tmp')]);
      expect(fs.files[p.join('/vault', '.noetec', 'device.json')], jsonEncode(device.toJson()));
      expect(fs.files.containsKey(p.join('/vault', '.noetec', 'device.json.tmp')), isFalse);
    });

    test('ensureDevice does not clobber an in-memory rename or HLC while a write is in flight', () async {
      final fs = _ControlledFileSystem();
      final service = DeviceServiceImpl(fs, FakeIdService());
      await service.ensureDevice('/vault', 'v1');

      fs.renameGate = Completer<void>();
      final rename = service.renameDevice('/vault', 'My Laptop');
      final reensure = service.ensureDevice('/vault', 'v1');
      final hlc = service.updateLastHlc('/vault', '1705312200000-0001-aaaaaaaa');
      fs.renameGate!.complete();

      await Future.wait([rename, reensure, hlc]);
      final rawOnDisk = fs.files[p.join('/vault', '.noetec', 'device.json')]!;
      final onDisk = DeviceIdentity.fromJson(jsonDecode(rawOnDisk) as Map<String, dynamic>);
      expect(service.currentDevice!.name, 'My Laptop');
      expect(service.currentDevice!.lastHlc, '1705312200000-0001-aaaaaaaa');
      expect(onDisk.name, 'My Laptop');
      expect(onDisk.lastHlc, '1705312200000-0001-aaaaaaaa');
    });

    test('late HLC write from a closed vault does not overwrite the newly opened vault device', () async {
      final fs = _ControlledFileSystem();
      final service = DeviceServiceImpl(fs, FakeIdService());
      await service.ensureDevice('/vault-a', 'va');
      fs.gateOnlyVaultA = true;
      fs.renameGate = Completer<void>();
      final stale = service.updateLastHlc('/vault-a', '1705312200000-0001-aaaaaaaa');

      service.clear();
      await service.ensureDevice('/vault-b', 'vb');
      final vaultBDevice = service.currentDevice!;
      fs.renameGate!.complete();
      await stale;

      expect(service.currentDevice!.uuid, vaultBDevice.uuid);
      expect(service.currentDevice!.lastHlc, isNull);
      final rawVaultB = fs.files[p.join('/vault-b', '.noetec', 'device.json')]!;
      final vaultBOnDisk = DeviceIdentity.fromJson(jsonDecode(rawVaultB) as Map<String, dynamic>);
      expect(vaultBOnDisk.lastHlc, isNull);
    });

    test('a failed rename preserves known-good device.json, removes .tmp, and keeps the chain usable', () async {
      final fs = _ControlledFileSystem();
      final service = DeviceServiceImpl(fs, FakeIdService());
      final device = await service.ensureDevice('/vault', 'v1');
      final devicePath = p.join('/vault', '.noetec', 'device.json');
      final tmpPath = p.join('/vault', '.noetec', 'device.json.tmp');
      final knownGood = fs.files[devicePath];

      fs.renameFailure = StateError('injected rename failure');
      await expectLater(service.renameDevice('/vault', 'New Name'), throwsA(isA<StateError>()));

      expect(fs.files[devicePath], knownGood);
      expect(fs.files.containsKey(tmpPath), isFalse);
      expect(service.currentDevice!.name, device.name);

      fs.renameFailure = null;
      final renamed = await service.renameDevice('/vault', 'New Name');
      expect(renamed.name, 'New Name');
      expect(fs.files.containsKey(tmpPath), isFalse);
    });
  });
}
