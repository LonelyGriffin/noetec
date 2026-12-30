// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Real-filesystem checks for IoSegmentPublisher (openspec/reference/sync-transactions-v3.md §9.1):
// temp file in the target's own directory, write+flush, rename over the
// target, no temp left after success or failure, and no partial target after
// an error.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('noetec_segment_publisher');
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  List<File> temps() => dir.listSync().whereType<File>().where((f) => p.basename(f.path).contains('.tmp-')).toList();

  test('publishes a new file with the exact bytes', () async {
    final target = p.join(dir.path, 'seg-1.active.jsonl');
    final bytes = utf8.encode('{"a":1}\n');

    await IoSegmentPublisher().publishAtomic(target, bytes);

    expect(File(target).readAsBytesSync(), orderedEquals(bytes));
    expect(temps(), isEmpty);
  });

  test('replaces an existing target: readers see old or new, never mixed', () async {
    final target = p.join(dir.path, 'seg-1.active.jsonl');
    final oldBytes = utf8.encode('{"old":true}\n');
    final newBytes = utf8.encode('{"new":true,"pad":"${'x' * 4096}"}\n');
    File(target).writeAsBytesSync(oldBytes);

    await IoSegmentPublisher().publishAtomic(target, newBytes);

    expect(File(target).readAsBytesSync(), orderedEquals(newBytes));
    expect(temps(), isEmpty);
  });

  test('a failed publish leaves the previous target intact and cleans the temp', () async {
    // A directory sitting at the target path is rejected before the rename:
    // nothing is moved or deleted, the temp is cleaned up.
    final targetPath = p.join(dir.path, 'seg-1.active.jsonl');
    final targetDir = Directory(targetPath)..createSync();

    await expectLater(IoSegmentPublisher().publishAtomic(targetPath, utf8.encode('{"x":1}\n')), throwsA(isA<FileSystemException>()));

    expect(targetDir.existsSync(), isTrue);
    expect(dir.listSync().whereType<File>(), isEmpty); // no temp, no partial target
  });

  test('repeated publications leave only the last complete version', () async {
    final target = p.join(dir.path, 'seg-1.active.jsonl');
    final publisher = IoSegmentPublisher();

    await publisher.publishAtomic(target, utf8.encode('v1\n'));
    await publisher.publishAtomic(target, utf8.encode('v2-${'y' * 8192}\n'));
    await publisher.publishAtomic(target, utf8.encode('v3\n'));

    expect(utf8.decode(File(target).readAsBytesSync()), 'v3\n');
    expect(temps(), isEmpty);
  });
}
