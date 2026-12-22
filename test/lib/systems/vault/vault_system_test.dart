// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';

import 'package:command_it/command_it.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/vault/recent_vaults_store.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

class FakeFileSystemService implements IFileSystemService {
  final Map<String, String> files = {};
  final Set<String> directories = {};

  int deleteDirectoryCalls = 0;
  Exception? Function(String path)? createDirectoryError;
  Exception? Function(String path)? writeFileError;
  Exception? deleteDirectoryError;

  String _normalize(String path) => path.replaceAll('\\', '/');

  @override
  Future<bool> directoryExists(String path) async => directories.contains(_normalize(path));

  @override
  Future<void> createDirectory(String path) async {
    final normalized = _normalize(path);
    final error = createDirectoryError?.call(normalized);
    if (error != null) throw error;
    // Mirror Directory.create(recursive: true): every ancestor exists afterwards.
    final segments = normalized.split('/');
    for (var i = 1; i <= segments.length; i++) {
      directories.add(segments.sublist(0, i).join('/'));
    }
  }

  @override
  Future<String> readFile(String path) async {
    final normalized = _normalize(path);
    if (!files.containsKey(normalized)) {
      throw Exception('File not found: $normalized');
    }
    return files[normalized]!;
  }

  @override
  Future<void> writeFile(String path, String content) async {
    final normalized = _normalize(path);
    final error = writeFileError?.call(normalized);
    if (error != null) throw error;
    files[normalized] = content;
  }

  @override
  Future<bool> fileExists(String path) async => files.containsKey(_normalize(path));

  @override
  Future<String?> pickDirectory() async => null;

  @override
  Future<List<FileEntry>> listDirectory(String path) async {
    final normalized = _normalize(path);
    final entries = <FileEntry>[];
    final seen = <String>{};

    for (final dir in directories) {
      if (dir.startsWith('$normalized/')) {
        final relative = dir.substring(normalized.length + 1);
        final name = relative.split('/').first;
        if (seen.add(name)) {
          entries.add(FileEntry(name: name, path: '$normalized/$name', isDirectory: true));
        }
      }
    }

    for (final file in files.keys) {
      if (file.startsWith('$normalized/')) {
        final relative = file.substring(normalized.length + 1);
        if (!relative.contains('/')) {
          entries.add(FileEntry(name: relative, path: file, isDirectory: false, lastModified: DateTime.now()));
        }
      }
    }

    return entries;
  }

  @override
  Future<void> deleteFile(String path) async {
    files.remove(_normalize(path));
  }

  @override
  Future<void> deleteDirectory(String path) async {
    deleteDirectoryCalls++;
    final error = deleteDirectoryError;
    if (error != null) throw error;
    final normalized = _normalize(path);
    directories.removeWhere((dir) => dir == normalized || dir.startsWith('$normalized/'));
    files.removeWhere((key, _) => key.startsWith('$normalized/'));
  }

  @override
  Future<void> renameFileOrDirectory(String oldPath, String newPath) async {}
}

class FakeRecentVaultsStore implements IRecentVaultsStore {
  List<VaultEntity> _vaults = [];

  Exception? addToRecentError;

  @override
  Future<List<VaultEntity>> loadRecentVaults() async => List.of(_vaults);

  @override
  Future<void> saveRecentVaults(List<VaultEntity> vaults) async {
    _vaults = List.of(vaults);
  }

  @override
  Future<void> addToRecent(VaultEntity vault) async {
    final error = addToRecentError;
    if (error != null) throw error;
    _vaults.removeWhere((existing) => existing.id == vault.id);
    _vaults.insert(0, vault);
  }

  @override
  Future<void> removeFromRecent(String vaultId) async {
    _vaults.removeWhere((existing) => existing.id == vaultId);
  }
}

class FakeIdService implements IIdService {
  int _counter = 0;

  @override
  String generateId() => 'test-id-${_counter++}';
}

class FakeDeviceService implements IDeviceService {
  final Map<String, DeviceIdentity> _devices = {};
  DeviceIdentity? _current;

  Exception? Function(String vaultRootPath, String vaultId)? ensureDeviceError;

  static String _key(String vaultRootPath) => vaultRootPath.replaceAll('\\', '/');

  @override
  DeviceIdentity? get currentDevice => _current;

  @override
  Future<DeviceIdentity> ensureDevice(String vaultRootPath, String vaultId) async {
    final error = ensureDeviceError?.call(vaultRootPath, vaultId);
    if (error != null) throw error;
    final key = _key(vaultRootPath);
    final existing = _devices[key];
    if (existing != null) {
      _current = existing;
      return existing;
    }
    final created = DeviceIdentity(uuid: 'test-device-uuid-${_devices.length}', name: 'test', createdAt: DateTime.now(), lastHlc: null);
    _devices[key] = created;
    _current = created;
    return created;
  }

  @override
  Future<DeviceIdentity> resetDeviceIdentity(String vaultRootPath, String newUuid, String name) async {
    final created = DeviceIdentity(uuid: newUuid, name: name, createdAt: DateTime.now(), lastHlc: null);
    _devices[_key(vaultRootPath)] = created;
    _current = created;
    return created;
  }

  @override
  Future<void> updateLastHlc(String vaultRootPath, String hlcKey) async {
    final current = _current;
    if (current == null) return;
    _current = current.withLastHlc(hlcKey);
    _devices[_key(vaultRootPath)] = _current!;
  }

  @override
  Future<DeviceIdentity> renameDevice(String vaultRootPath, String newName) async {
    final current = _current;
    if (current == null) throw StateError('no device');
    _current = current.withName(newName);
    _devices[_key(vaultRootPath)] = _current!;
    return _current!;
  }

  @override
  void clear() {
    _current = null;
  }
}

void main() {
  group('VaultSystem —', () {
    late FakeFileSystemService fakeFileSystem;
    late FakeRecentVaultsStore fakeRepository;
    late FakeIdService fakeIdService;
    late FakeDeviceService fakeDeviceService;
    late VaultSystem vaultSystem;
    late Object? bootstrapFailure;
    late int bootstrapCalls;
    late VaultEntity? bootstrappedVault;

    setUp(() {
      Command.globalExceptionHandler = (_, _) {};
      fakeFileSystem = FakeFileSystemService();
      fakeRepository = FakeRecentVaultsStore();
      fakeIdService = FakeIdService();
      fakeDeviceService = FakeDeviceService();
      bootstrapFailure = null;
      bootstrapCalls = 0;
      bootstrappedVault = null;
      // The owner bootstrap is a mandatory constructor callback; tests drive
      // it through [bootstrapFailure] (a failing bootstrap) and observe
      // [bootstrapCalls]/[bootstrappedVault].
      vaultSystem = VaultSystem(
        fakeFileSystem,
        fakeRepository,
        fakeIdService,
        fakeDeviceService,
        onVaultCreated: (vault) async {
          bootstrapCalls++;
          bootstrappedVault = vault;
          final failure = bootstrapFailure;
          if (failure != null) {
            Error.throwWithStackTrace(failure, StackTrace.current);
          }
        },
      );
    });

    tearDown(() {
      vaultSystem.dispose();
      Command.globalExceptionHandler = null;
    });

    test('createVault — creates vault on disk and sets currentVault', () async {
      await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));

      expect(vaultSystem.currentVault.value, isNotNull);
      expect(vaultSystem.currentVault.value!.name, equals('my-vault'));
      expect(vaultSystem.currentVault.value!.rootPath.endsWith('my-vault'), isTrue);
      expect(fakeFileSystem.files.keys.any((key) => key.endsWith('.noetec/vault.json')), isTrue);
      expect(fakeFileSystem.directories.any((dir) => dir.endsWith('.noetec')), isTrue);
    });

    test('createVault — adds vault to recentVaults', () async {
      await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));

      expect(vaultSystem.recentVaults, hasLength(1));
      expect(vaultSystem.recentVaults.first.rootPath.endsWith('my-vault'), isTrue);
    });

    test('createVault — throws DirectoryAlreadyExistsException on existing dir', () async {
      fakeFileSystem.directories.add('/test/existing');

      await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'existing')), throwsA(isA<DirectoryAlreadyExistsException>()));
    });

    group('createVault failure compensation —', () {
      bool hasPartialState(String root) => fakeFileSystem.directories.any((dir) => dir.startsWith('$root/')) || fakeFileSystem.files.keys.any((key) => key.startsWith('$root/'));

      test('pre-existing directory is left untouched and no cleanup runs', () async {
        fakeFileSystem.directories.add('/test/existing');
        fakeFileSystem.files['/test/existing/keep.txt'] = 'keep';

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'existing')), throwsA(isA<DirectoryAlreadyExistsException>()));

        expect(fakeFileSystem.directories, contains('/test/existing'));
        expect(fakeFileSystem.files['/test/existing/keep.txt'], 'keep');
        expect(fakeFileSystem.deleteDirectoryCalls, 0);
      });

      test('failure before the vault directory exists skips cleanup and allows retry', () async {
        fakeFileSystem.createDirectoryError = (path) => path.endsWith('.noetec') ? Exception('mkdir failed') : null;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(isA<Exception>()));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 0);

        fakeFileSystem.createDirectoryError = null;
        await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
        expect(vaultSystem.currentVault.value, isNotNull);
      });

      test('failure creating a subdirectory removes the partial directory and allows retry', () async {
        fakeFileSystem.createDirectoryError = (path) => path.contains('/.sync') ? Exception('mkdir failed') : null;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(isA<Exception>()));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);

        fakeFileSystem.createDirectoryError = null;
        await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
        expect(vaultSystem.currentVault.value, isNotNull);
      });

      test('failure writing vault.json removes the partial directory and allows retry', () async {
        fakeFileSystem.writeFileError = (path) => path.endsWith('vault.json') ? Exception('write failed') : null;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(isA<Exception>()));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);

        fakeFileSystem.writeFileError = null;
        await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
        expect(vaultSystem.currentVault.value, isNotNull);
      });

      test('failure in ensureDevice removes the partial directory and allows retry', () async {
        fakeDeviceService.ensureDeviceError = (_, _) => Exception('device failed');

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(isA<Exception>()));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);
        expect(vaultSystem.currentVault.value, isNull);
        expect(fakeDeviceService.currentDevice, isNull);

        fakeDeviceService.ensureDeviceError = null;
        await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
        expect(vaultSystem.currentVault.value, isNotNull);
      });

      test('onVaultCreated bootstrap failure propagates, removes the partial directory, and allows retry', () async {
        final bootstrapError = Exception('bootstrap failed');
        bootstrapFailure = bootstrapError;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(same(bootstrapError)));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);
        expect(vaultSystem.currentVault.value, isNull);
        expect(fakeDeviceService.currentDevice, isNull);

        bootstrapFailure = null;
        await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
        expect(vaultSystem.currentVault.value, isNotNull);
      });

      test('createVault awaits the owner bootstrap before announcing the vault', () async {
        final announced = <VaultEntity>[];
        final sub = vaultSystem.vaultCreated.listen(announced.add);

        await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
        await pumpEventQueue();

        expect(bootstrapCalls, 1);
        expect(bootstrappedVault, isNotNull);
        expect(announced, hasLength(1));
        // The vault is open and the bootstrap has completed by the time the
        // creation is announced: listeners see an established owner.
        expect(announced.single.id, bootstrappedVault!.id);
        expect(vaultSystem.currentVault.value!.id, bootstrappedVault!.id);
        await sub.cancel();
      });

      test('post-bootstrap addToRecent failure keeps the valid vault and state', () async {
        final recentError = Exception('recents store failed');
        fakeRepository.addToRecentError = recentError;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(same(recentError)));

        // Past the compensation boundary: the error fails the command but the
        // valid vault, its on-disk state, and the notifiers must survive.
        expect(bootstrapCalls, 1);
        expect(fakeFileSystem.directories.any((dir) => dir.startsWith('/test/my-vault/')), isTrue);
        expect(fakeFileSystem.files.keys.any((key) => key.endsWith('.noetec/vault.json')), isTrue);
        expect(fakeFileSystem.deleteDirectoryCalls, 0);
        expect(vaultSystem.currentVault.value, isNotNull);
        expect(vaultSystem.currentVault.value!.name, 'my-vault');
        expect(fakeDeviceService.currentDevice, isNotNull);
      });

      test('device restore failure still cleans up and propagates the original bootstrap error', () async {
        fakeFileSystem.files['/existing/path/.noetec/vault.json'] =
            '{"id":"existing-id","name":"Existing",'
            '"rootPath":"/existing/path",'
            '"createdAt":"2026-01-01T00:00:00.000Z"}';
        await vaultSystem.openVaultCommand.runAsync('/existing/path');
        await fakeDeviceService.renameDevice('/existing/path', 'old-device');

        final bootstrapError = Exception('bootstrap failed');
        bootstrapFailure = bootstrapError;
        // The creation itself succeeds through ensureDevice; only the rollback
        // re-ensure of the previous vault's device fails.
        fakeDeviceService.ensureDeviceError = (root, _) => root.replaceAll('\\', '/') == '/existing/path' ? Exception('restore failed') : null;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(same(bootstrapError)));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);
        expect(vaultSystem.currentVault.value!.id, 'existing-id');
      });

      test('failure with a vault already open restores the previous vault and device', () async {
        fakeFileSystem.files['/existing/path/.noetec/vault.json'] =
            '{"id":"existing-id","name":"Existing",'
            '"rootPath":"/existing/path",'
            '"createdAt":"2026-01-01T00:00:00.000Z"}';
        await vaultSystem.openVaultCommand.runAsync('/existing/path');
        final previousDevice = fakeDeviceService.currentDevice!;
        await fakeDeviceService.renameDevice('/existing/path', 'old-device');

        final bootstrapError = Exception('bootstrap failed');
        bootstrapFailure = bootstrapError;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(same(bootstrapError)));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);
        expect(vaultSystem.currentVault.value, isNotNull);
        expect(vaultSystem.currentVault.value!.id, 'existing-id');
        expect(vaultSystem.currentVault.value!.rootPath, '/existing/path');
        expect(fakeDeviceService.currentDevice, isNotNull);
        expect(fakeDeviceService.currentDevice!.uuid, previousDevice.uuid);
        expect(fakeDeviceService.currentDevice!.name, 'old-device');
      });

      test('failure before ensureDevice with a vault already open leaves the previous state untouched', () async {
        fakeFileSystem.files['/existing/path/.noetec/vault.json'] =
            '{"id":"existing-id","name":"Existing",'
            '"rootPath":"/existing/path",'
            '"createdAt":"2026-01-01T00:00:00.000Z"}';
        await vaultSystem.openVaultCommand.runAsync('/existing/path');
        await fakeDeviceService.renameDevice('/existing/path', 'old-device');

        fakeFileSystem.createDirectoryError = (path) => path.contains('/.sync') ? Exception('mkdir failed') : null;

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(isA<Exception>()));

        expect(hasPartialState('/test/my-vault'), isFalse);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);
        expect(vaultSystem.currentVault.value!.id, 'existing-id');
        expect(fakeDeviceService.currentDevice!.name, 'old-device');
      });

      test('cleanup failure is logged and the original error still propagates', () async {
        final writeError = Exception('write failed');
        fakeFileSystem.writeFileError = (path) => path.endsWith('vault.json') ? writeError : null;
        fakeFileSystem.deleteDirectoryError = Exception('cleanup failed');

        await expectLater(vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault')), throwsA(same(writeError)));

        expect(hasPartialState('/test/my-vault'), isTrue);
        expect(fakeFileSystem.deleteDirectoryCalls, 1);
      });
    });

    test('openVault — opens valid vault and sets currentVault', () async {
      fakeFileSystem.files['/existing/path/.noetec/vault.json'] =
          '{"id":"existing-id","name":"Existing",'
          '"rootPath":"/existing/path",'
          '"createdAt":"2026-01-01T00:00:00.000Z"}';

      await vaultSystem.openVaultCommand.runAsync('/existing/path');

      expect(vaultSystem.currentVault.value, isNotNull);
      expect(vaultSystem.currentVault.value!.id, equals('existing-id'));
    });

    test('openVault — throws InvalidVaultException on non-vault path', () async {
      await expectLater(vaultSystem.openVaultCommand.runAsync('/non/vault'), throwsA(isA<InvalidVaultException>()));
    });

    test('openVault — rejects malformed and non-object manifests', () async {
      for (final content in ['not json', '[]', '{"id":1}']) {
        fakeFileSystem.files['/existing/path/.noetec/vault.json'] = content;

        await expectLater(vaultSystem.openVaultCommand.runAsync('/existing/path'), throwsA(isA<InvalidVaultException>()));
      }
    });

    test('openVault — after moving a vault, rootPath is the actual directoryPath on POSIX', () async {
      final movedPath = p.posix.join('/mnt', 'moved', 'vault');
      final oldPath = p.posix.join('/home', 'old', 'vault');
      fakeFileSystem.files[p.posix.join(movedPath, '.noetec', 'vault.json')] = jsonEncode(
        VaultEntity(id: 'moved-id', name: 'Moved', rootPath: oldPath, createdAt: DateTime.utc(2026)).toMap(),
      );

      final opened = await vaultSystem.openVaultCommand.runAsync(movedPath);

      expect(opened!.rootPath, movedPath);
      expect(vaultSystem.currentVault.value!.rootPath, movedPath);
      expect(fakeFileSystem.directories, contains(p.posix.join(movedPath, '.sync', 'streams')));
      expect(fakeFileSystem.directories, contains(p.posix.join(movedPath, '.sync', 'blobs', 'sha256')));
      expect(fakeFileSystem.directories.any((dir) => dir.startsWith(oldPath)), isFalse);
      expect(fakeDeviceService.currentDevice, isNotNull);
    });

    test('openVault — after moving a vault, rootPath is the actual directoryPath on Windows', () async {
      final movedPath = p.windows.join(r'C:\', 'moved', 'vault');
      final oldPath = p.windows.join(r'D:\', 'old', 'vault');
      final manifestKey = p.windows.join(movedPath, '.noetec', 'vault.json').replaceAll('\\', '/');
      fakeFileSystem.files[manifestKey] = jsonEncode(VaultEntity(id: 'win-moved-id', name: 'WinMoved', rootPath: oldPath, createdAt: DateTime.utc(2026)).toMap());

      final opened = await vaultSystem.openVaultCommand.runAsync(movedPath);

      expect(opened!.rootPath, movedPath);
      expect(vaultSystem.currentVault.value!.rootPath, movedPath);
      expect(fakeDeviceService.currentDevice, isNotNull);
    });

    test('closeVault — sets currentVault to null', () async {
      await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
      expect(vaultSystem.currentVault.value, isNotNull);

      await vaultSystem.closeVaultCommand.runAsync();
      expect(vaultSystem.currentVault.value, isNull);
    });

    test('closeVault — delivers closing synchronously and awaits slow async listeners before clearing state', () async {
      await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
      final slow = Completer<void>();
      var deliveredSynchronously = false;
      var vaultStillOpenDuringWait = false;
      var slowFinished = false;
      final sub = vaultSystem.closing.listen((event) {
        deliveredSynchronously = true;
        vaultStillOpenDuringWait = vaultSystem.currentVault.value != null;
        event.waitFor(slow.future.then((_) => slowFinished = true));
      });
      addTearDown(sub.cancel);

      final closeFuture = vaultSystem.closeVaultCommand.runAsync();
      expect(deliveredSynchronously, isFalse, reason: 'command_it schedules execution asynchronously');

      await pumpEventQueue();
      expect(deliveredSynchronously, isTrue);
      expect(vaultStillOpenDuringWait, isTrue);
      expect(slowFinished, isFalse);
      expect(vaultSystem.currentVault.value, isNotNull);

      slow.complete();
      await closeFuture;
      expect(slowFinished, isTrue);
      expect(vaultSystem.currentVault.value, isNull);
      expect(fakeDeviceService.currentDevice, isNull);
    });

    test('closeVault — waits for all listeners on error, clears state in finally, and fails the command', () async {
      await vaultSystem.createVaultCommand.runAsync((parentPath: '/test', vaultName: 'my-vault'));
      final failure = StateError('session save failed');
      final slow = Completer<void>();
      var slowFinished = false;
      final sub = vaultSystem.closing.listen((event) {
        event.waitFor(Future<void>.error(failure));
        event.waitFor(slow.future.then((_) => slowFinished = true));
      });
      addTearDown(sub.cancel);

      final closeFuture = expectLater(vaultSystem.closeVaultCommand.runAsync(), throwsA(same(failure)));
      await pumpEventQueue();
      expect(slowFinished, isFalse);
      expect(vaultSystem.currentVault.value, isNotNull);

      slow.complete();
      await closeFuture;
      expect(slowFinished, isTrue);
      expect(vaultSystem.currentVault.value, isNull);
      expect(fakeDeviceService.currentDevice, isNull);
    });

    test('init — loads recent vaults from repository', () async {
      final vault = VaultEntity(id: 'saved-id', name: 'Saved', rootPath: '/saved/path', createdAt: DateTime.utc(2026, 1, 1));
      await fakeRepository.addToRecent(vault);

      await vaultSystem.init();

      expect(vaultSystem.recentVaults, hasLength(1));
      expect(vaultSystem.recentVaults.first.id, equals('saved-id'));
    });
  });
}
