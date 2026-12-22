// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;
  late FileSystemServiceImpl fs;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec_fs_test_');
    fs = FileSystemServiceImpl();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('FileSystemServiceImpl.renameFileOrDirectory —', () {
    test('renames a file and preserves its contents', () async {
      final source = p.join(tempDir.path, 'source.txt');
      final target = p.join(tempDir.path, 'nested', 'target.txt');
      await Directory(p.dirname(target)).create(recursive: true);
      await File(source).writeAsString('payload');

      await fs.renameFileOrDirectory(source, target);

      expect(await File(source).exists(), isFalse);
      expect(await File(target).readAsString(), 'payload');
    });

    test('renames a directory recursively using native package:path joins', () async {
      final source = p.join(tempDir.path, 'old-dir');
      final target = p.join(tempDir.path, 'new-dir');
      final child = p.join(source, 'child.txt');
      await Directory(source).create();
      await File(child).writeAsString('child-payload');

      await fs.renameFileOrDirectory(source, target);

      expect(await Directory(source).exists(), isFalse);
      expect(await File(p.join(target, 'child.txt')).readAsString(), 'child-payload');
    });

    test('normalizes mixed-separator paths built with package:path before renaming', () async {
      final source = p.normalize(p.join(tempDir.path, 'dir', 'old.txt'));
      final target = p.normalize(p.join(tempDir.path, 'dir', 'new.txt'));
      await Directory(p.dirname(source)).create(recursive: true);
      await File(source).writeAsString('normalized');

      await fs.renameFileOrDirectory(source, target);

      expect(await File(source).exists(), isFalse);
      expect(await File(target).readAsString(), 'normalized');
    });

    test('throws FileSystemException when the source does not exist', () async {
      final missing = p.join(tempDir.path, 'missing.txt');
      final target = p.join(tempDir.path, 'target.txt');

      await expectLater(fs.renameFileOrDirectory(missing, target), throwsA(isA<FileSystemException>()));
      expect(await File(target).exists(), isFalse);
    });

    test('throws FileSystemException for a missing directory source without clobbering the target', () async {
      final missing = p.join(tempDir.path, 'missing-dir');
      final target = p.join(tempDir.path, 'existing-dir');
      await Directory(target).create();
      final keep = File(p.join(target, 'keep.txt'));
      await keep.writeAsString('keep');

      await expectLater(fs.renameFileOrDirectory(missing, target), throwsA(isA<FileSystemException>()));
      expect(await keep.readAsString(), 'keep');
    });
  });
}
