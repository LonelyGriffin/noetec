// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'test_fakes.dart';

void main() {
  group('FakeFileSystemService host-native paths —', () {
    test('resolves mixed-separator native paths to the same entries', () async {
      final fs = FakeFileSystemService();
      final root = p.join('vault', '.sync');
      final streams = p.join(root, 'streams');
      final seg = p.join(streams, 'seg-0001.active.jsonl');

      await fs.createDirectory(streams);
      await fs.writeFile(seg, 'payload');

      final mixedRoot = root.contains(r'\') ? 'vault/.sync' : r'vault\.sync';
      expect(await fs.directoryExists(mixedRoot), isTrue);
      expect(await fs.fileExists(p.join(root, 'streams', 'seg-0001.active.jsonl')), isTrue);
      expect(await fs.readFile(seg), 'payload');

      final mixedTarget = root.contains(r'\') ? r'vault\.sync\moved' : 'vault/.sync/moved';
      await fs.renameFileOrDirectory(streams, mixedTarget);
      expect(await fs.fileExists(seg), isFalse);
      expect(await fs.readFile(p.join(root, 'moved', 'seg-0001.active.jsonl')), 'payload');

      await fs.deleteDirectory(mixedRoot);
      expect(await fs.directoryExists(root), isFalse);
      expect(await fs.fileExists(p.join(root, 'moved', 'seg-0001.active.jsonl')), isFalse);
    });
  });

  group('FakeFileSystemService Windows paths —', () {
    late FakeFileSystemService fs;

    setUp(() {
      fs = FakeFileSystemService(context: p.windows);
    });

    test('creates ancestors recursively and lists immediate native children', () async {
      final root = p.windows.join(r'C:\vault', '.sync');
      final streams = p.windows.join(root, 'streams');
      final seg = p.windows.join(streams, 'seg-0001.active.jsonl');

      await fs.createDirectory(streams);
      await fs.writeFile(seg, 'payload');
      await fs.writeFile(p.windows.join(root, 'users.json'), '{}');

      expect(await fs.directoryExists(r'C:\vault'), isTrue);
      final entries = await fs.listDirectory('C:/vault/.sync');
      expect(entries.map((e) => e.name).toSet(), {'streams', 'users.json'});
      expect(entries.singleWhere((e) => e.name == 'users.json').path, p.windows.join(root, 'users.json'));
      expect((await fs.listDirectory(streams)).single.path, seg);
    });

    test('rename moves directory children recursively and rejects a missing source', () async {
      final from = p.windows.join(r'C:\vault', 'old');
      final nested = p.windows.join(from, 'nested');
      final to = p.windows.join(r'C:\vault', 'new');

      await fs.createDirectory(nested);
      await fs.writeFile(p.windows.join(nested, 'child.txt'), 'child-payload');

      await fs.renameFileOrDirectory('C:/vault/old', r'C:\vault\new');

      expect(await fs.directoryExists(from), isFalse);
      expect(await fs.directoryExists(nested), isFalse);
      expect(await fs.readFile(p.windows.join(to, 'nested', 'child.txt')), 'child-payload');

      final keep = p.windows.join(to, 'keep.txt');
      await fs.writeFile(keep, 'keep');
      await expectLater(fs.renameFileOrDirectory(r'C:\vault\missing', to), throwsA(isA<FileSystemException>()));
      expect(await fs.readFile(keep), 'keep');
    });

    test('rejects renaming a directory into itself and keeps keys case-sensitive', () async {
      await fs.createDirectory(r'C:\vault');
      await fs.writeFile(r'C:\vault\keep.txt', 'keep');

      await expectLater(fs.renameFileOrDirectory('C:/vault', r'C:\vault\nested'), throwsA(isA<FileSystemException>()));
      expect(await fs.directoryExists(r'C:\vault'), isTrue);
      expect(await fs.readFile(r'C:\vault\keep.txt'), 'keep');

      expect(await fs.fileExists(r'c:\vault\keep.txt'), isFalse);
      await expectLater(fs.renameFileOrDirectory(r'c:\vault\keep.txt', r'c:\vault\renamed.txt'), throwsA(isA<FileSystemException>()));
      expect(await fs.readFile(r'C:\vault\keep.txt'), 'keep');
    });

    test('deleteDirectory removes descendants regardless of separator spelling', () async {
      final root = p.windows.join(r'C:\vault', '.noetec');
      final cache = p.windows.join(root, 'cache');

      await fs.createDirectory(cache);
      await fs.writeFile(p.windows.join(cache, 'index.sqlite'), 'db');
      await fs.deleteDirectory('C:/vault/.noetec');

      expect(await fs.directoryExists(root), isFalse);
      expect(await fs.directoryExists(cache), isFalse);
      expect(await fs.fileExists(p.windows.join(cache, 'index.sqlite')), isFalse);
    });
  });

  group('FakeFileSystemService POSIX paths —', () {
    late FakeFileSystemService fs;

    setUp(() {
      fs = FakeFileSystemService(context: p.posix);
    });

    test('rename and delete handle descendants and reject a missing source', () async {
      const from = '/vault/old';
      const nested = '/vault/old/nested';

      await fs.createDirectory(nested);
      await fs.writeFile('$nested/child.txt', 'child-payload');

      await fs.renameFileOrDirectory(from, '/vault/new');
      expect(await fs.directoryExists(from), isFalse);
      expect(await fs.readFile('/vault/new/nested/child.txt'), 'child-payload');
      await expectLater(fs.renameFileOrDirectory('/vault/missing', '/vault/new'), throwsA(isA<FileSystemException>()));

      await fs.deleteDirectory('/vault/new');
      expect(await fs.directoryExists('/vault/new'), isFalse);
      expect(await fs.fileExists('/vault/new/nested/child.txt'), isFalse);
    });

    test('treats a backslash as an ordinary filename character, not a separator', () async {
      const literal = '/vault/a\\b';
      await fs.createDirectory('/vault');
      await fs.writeFile(literal, 'literal');

      final entries = await fs.listDirectory('/vault');
      expect(entries.single.name, r'a\b');
      expect(entries.single.path, literal);

      await expectLater(fs.deleteDirectory('/vault/a'), throwsA(isA<FileSystemException>()));
      expect(await fs.readFile(literal), 'literal');
      expect(await fs.directoryExists('/vault'), isTrue);
    });

    test('rejects renaming a directory into itself', () async {
      await fs.createDirectory('/vault');
      await fs.writeFile('/vault/keep.txt', 'keep');

      await expectLater(fs.renameFileOrDirectory('/vault', '/vault/nested'), throwsA(isA<FileSystemException>()));
      expect(await fs.readFile('/vault/keep.txt'), 'keep');
    });
  });

  group('FakeFileSystemService missing entry semantics —', () {
    test('readFile, deleteFile, and deleteDirectory throw FileSystemException when absent', () async {
      final fs = FakeFileSystemService();
      await expectLater(fs.readFile('missing.txt'), throwsA(isA<FileSystemException>()));
      await expectLater(fs.deleteFile('missing.txt'), throwsA(isA<FileSystemException>()));
      await expectLater(fs.deleteDirectory('missing-dir'), throwsA(isA<FileSystemException>()));
    });

    test('writeFile throws FileSystemException until the parent directory exists', () async {
      final fs = FakeFileSystemService();
      final dir = p.join('vault', '.noetec');
      final file = p.join(dir, 'vault.json');

      await expectLater(fs.writeFile(file, '{}'), throwsA(isA<FileSystemException>()));
      expect(fs.files, isEmpty);

      await fs.createDirectory(dir);
      await fs.writeFile(file, '{}');
      expect(await fs.readFile(file), '{}');
    });
  });
}
