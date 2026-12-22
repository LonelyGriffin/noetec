// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../scripts/common/integration_test_runner.dart';

void main() {
  test('discovers integration tests recursively and ignores helpers', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-integration-discovery-');
    addTearDown(() => temp.delete(recursive: true));
    final nested = Directory(p.join(temp.path, 'editor'))..createSync();
    final rootTest = File(p.join(temp.path, 'root_test.dart'))..writeAsStringSync('');
    final nestedTest = File(p.join(nested.path, 'editing_test.dart'))..writeAsStringSync('');
    File(p.join(nested.path, 'helper.dart')).writeAsStringSync('');

    expect(discoverIntegrationTestFiles(temp), [rootTest.path, nestedTest.path]..sort());
  });

  test('returns no files for a missing integration directory', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-integration-discovery-');
    addTearDown(() => temp.delete(recursive: true));
    expect(discoverIntegrationTestFiles(Directory(p.join(temp.path, 'missing'))), isEmpty);
  });
}
