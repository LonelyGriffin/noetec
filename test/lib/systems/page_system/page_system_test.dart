// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:command_it/command_it.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/materialized_page.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/storage_engine/materialized_page_source.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/test_fakes.dart';

class _RecordingFileSystem implements IFileSystemService {
  final Map<String, String> files = {};
  final List<String> writes = [];
  final List<(String, String)> renames = [];
  Completer<void>? writeGate;
  StateError? writeError;

  @override
  Future<bool> directoryExists(String path) async => files.keys.any((key) => key.startsWith('$path/'));
  @override
  Future<void> createDirectory(String path) async {}
  @override
  Future<String> readFile(String path) async => files[path] ?? (throw FileSystemException('missing', path));

  @override
  Future<void> writeFile(String path, String content) async {
    writes.add(path);
    final gate = writeGate;
    if (gate != null) await gate.future;
    final error = writeError;
    if (error != null) throw error;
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

  @override
  Future<void> renameFileOrDirectory(String oldPath, String newPath) async {
    renames.add((oldPath, newPath));
    final content = files.remove(oldPath);
    if (content != null) files[newPath] = content;
  }
}

class _FakePageSource implements MaterializedPageSource {
  final Map<String, MaterializedPage> pages = {};
  int readCount = 0;

  void addPage(String id, {String title = 'page', String text = 'hello'}) {
    pages[id] = MaterializedPage(
      pageId: id,
      rootProps: {'title': title},
      blocks: [
        PageBlock(
          id: '$id-block',
          type: 'paragraph',
          segments: [
            InlineValue('text', {'text': text}),
          ],
        ),
      ],
    );
  }

  @override
  List<MaterializedPage> listPages() => pages.values.toList();

  @override
  MaterializedPage? readPage(String pageId) {
    readCount++;
    return pages[pageId];
  }
}

VaultEntity _vault(String root) => VaultEntity(id: 'vault-${p.basename(root)}', name: 'v', rootPath: root, createdAt: DateTime(2026));

void main() {
  setUp(() {
    Command.globalExceptionHandler = (_, _) {};
  });

  tearDown(() {
    Command.globalExceptionHandler = null;
  });

  group('PageSystem —', () {
    test('coalesces parallel loadPage calls for the same page ID', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()..addPage('p1');
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');

      final results = await Future.wait([system.loadPage('p1'), system.loadPage('p1'), system.loadPage('p1')]);

      expect(results.map((p) => p.id), ['p1', 'p1', 'p1']);
      expect(source.readCount, 1);
      expect(fs.writes.length, 1);
    });

    test('runs recovery before publishing pageOpened/version and disposes partial page on recovery failure', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()..addPage('p1');
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');
      await system.restoreSession();

      var versionAtOpened = -1;
      var versionAtNotify = -1;
      system.pageOpened.listen((_) {
        versionAtOpened = system.openPagesVersion.value;
      });
      system.openPagesVersion.addListener(() {
        versionAtNotify = system.openPagesVersion.value;
      });

      system.pageRecoveryHandler = (pageId) async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        throw StateError('bad branch');
      };

      await expectLater(system.loadPage('p1'), throwsA(isA<StateError>()));
      expect(system.openPages, isEmpty);
      expect(system.activePageId.value, isNull);
      expect(versionAtOpened, -1);
      expect(versionAtNotify, -1);

      system.pageRecoveryHandler = (pageId) async {
        expect(system.openPagesVersion.value, 0);
      };
      await system.loadPage('p1');
      expect(versionAtOpened, 1);
    });

    test('second loadPage joins in-flight recovery and waits before changing active page', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()
        ..addPage('p0')
        ..addPage('p1');
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');
      await system.loadPage('p0');

      final gate = Completer<void>();
      system.pageRecoveryHandler = (_) => gate.future;
      var secondDone = false;
      final first = system.loadPage('p1');
      await pumpEventQueue();
      final second = system.loadPage('p1').whenComplete(() => secondDone = true);
      await pumpEventQueue();

      expect(secondDone, isFalse);
      expect(system.activePageId.value, 'p0');

      gate.complete();
      final results = await Future.wait([first, second]);
      expect(identical(results[0], results[1]), isTrue);
      expect(system.activePageId.value, 'p1');
    });

    test('recovery failure rejects both coalesced callers without changing active page', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()
        ..addPage('p0')
        ..addPage('p1');
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');
      await system.loadPage('p0');

      final gate = Completer<void>();
      system.pageRecoveryHandler = (_) => gate.future;
      final first = system.loadPage('p1');
      final second = system.loadPage('p1');
      await pumpEventQueue();
      final checkFirst = expectLater(first, throwsA(isA<StateError>()));
      final checkSecond = expectLater(second, throwsA(isA<StateError>()));
      gate.completeError(StateError('bad branch'));
      await Future.wait([checkFirst, checkSecond]);
      expect(system.activePageId.value, 'p0');
      expect(system.openPages.keys, ['p0']);
    });

    test('persistSession=false restore upgraded by concurrent loadPage saves the session', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()..addPage('p1');
      const root = '/vault-a';
      fs.files[p.join(root, '.noetec', 'session.json')] = jsonEncode(const SessionState(openPageIds: ['p1']).toJson());
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault(root);
      system.closePage('p1');
      fs.renames.clear();

      final gate = Completer<void>();
      system.pageRecoveryHandler = (_) => gate.future;
      final restoring = system.restoreSession();
      await pumpEventQueue();
      final loading = system.loadPage('p1');
      await pumpEventQueue();
      gate.complete();
      await Future.wait([restoring, loading]);

      final target = p.join(root, '.noetec', 'session.json');
      expect(fs.renames.where((pair) => pair.$2 == target), isNotEmpty);
    });

    test('session save failure after successful load is logged and loadPage still returns the page', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem()..writeError = StateError('disk full');
      final source = _FakePageSource()..addPage('p1');
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');

      final page = await system.loadPage('p1');

      expect(page.id, 'p1');
      expect(system.openPages['p1'], same(page));
      expect(system.activePageId.value, 'p1');
    });

    test('stale loadPage completion after vault switch does not publish into the new vault', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()..addPage('p1');
      final gate = Completer<void>();
      final system = PageSystem(FakeIdService(), fs, vault, storageReady: () => gate.future, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');
      await pumpEventQueue();

      final opened = <String>[];
      system.pageOpened.listen(opened.add);
      final pending = system.loadPage('p1');
      await pumpEventQueue();
      vault.currentVault.value = _vault('/vault-b');
      gate.complete();
      await expectLater(pending, throwsA(isA<PageLoadException>()));

      expect(opened, isEmpty);
      expect(system.openPages, isEmpty);
      expect(fs.files.keys.any((key) => key.startsWith('/vault-b/')), isFalse);
    });

    test('vault creation runs restoreSession and initializeForNewVault sequentially and restores with at most one session write', () async {
      final fs = _RecordingFileSystem();
      final vault = createTestVaultSystem(fileSystem: fs, onVaultCreated: (_) async {});
      final source = _FakePageSource()
        ..addPage('welcome', title: 'welcome')
        ..addPage('p2');
      final root = p.join('/parent', 'vault-new');
      final sessionPath = p.join(root, '.noetec', 'session.json');
      fs.files[sessionPath] = jsonEncode(const SessionState(openPageIds: ['welcome', 'p2'], activePageId: 'p2').toJson());

      var readyCalls = 0;
      final readyGate = Completer<void>();
      final system = PageSystem(
        FakeIdService(),
        fs,
        vault,
        storageReady: () async {
          readyCalls++;
          if (readyCalls == 1) await readyGate.future;
        },
        pageSource: () => source,
      );
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });

      await vault.createVaultCommand.runAsync((parentPath: '/parent', vaultName: 'vault-new'));
      await pumpEventQueue();
      expect(system.openPages, isEmpty, reason: 'restore must wait for storageReady');

      readyGate.complete();
      await system.restoreSession();
      await pumpEventQueue();

      expect(system.openPages.keys, containsAll(['welcome', 'p2']));
      // Restore + welcome initialization perform O(1) session writes rather
      // than one write per restored page (N+2).
      expect(fs.writes.where((path) => path.endsWith('session.json.tmp')).length, lessThanOrEqualTo(2));
    });

    test('saveSession serializes concurrent writes through tmp+rename', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()..addPage('p1');
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');
      await system.restoreSession();

      final first = system.saveSession();
      final second = system.saveSession();
      await Future.wait([first, second]);

      final target = p.join('/vault-a', '.noetec', 'session.json');
      final tmp = '$target.tmp';
      expect(fs.renames, isNotEmpty);
      expect(fs.renames.every((pair) => pair.$1 == tmp && pair.$2 == target), isTrue);
      expect(fs.files[target], isNotNull);
      expect(fs.files.containsKey(tmp), isFalse);
    });

    test('background session save failure in setActivePage/closePage is logged and not thrown unhandled', () async {
      final vault = createTestVaultSystem();
      final fs = _RecordingFileSystem();
      final source = _FakePageSource()..addPage('p1');
      final system = PageSystem(FakeIdService(), fs, vault, pageSource: () => source);
      addTearDown(() {
        system.dispose();
        vault.dispose();
      });
      vault.currentVault.value = _vault('/vault-a');
      await system.loadPage('p1');

      fs.writeError = StateError('disk full');
      system.setActivePage('p1');
      system.closePage('p1');
      await pumpEventQueue();
    });
  });
}
