// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Self-review regressions for path and identity safety: identity parts
// must never produce unsafe native paths, and the file transport rejects
// anything but simple names so no read can escape the peer's sync root.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/journal_test_vault.dart';

void main() {
  test('StreamId rejects backslash, colon, and control characters', () {
    expect(() => StreamId('user\\evil', 'device-1'), throwsFormatException);
    expect(() => StreamId('user:evil', 'device-1'), throwsFormatException);
    expect(() => StreamId('user\x01evil', 'device-1'), throwsFormatException);
    expect(() => StreamId.parse('user--de\x7Fvice'), throwsFormatException);
    // Canonical IDs still parse.
    expect(
      StreamId('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee').canonical,
      '11111111-2222-3333-4444-555555555555--aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
    );
  });

  test('FileSyncTransport rejects traversal and non-simple names without touching the filesystem', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-paths-');
    try {
      final syncRoot = Directory(p.join(temp.path, '.sync'));
      final streamDir = Directory(p.join(syncRoot.path, 'streams', streamA1.canonical));
      await streamDir.create(recursive: true);
      await File(p.join(streamDir.path, 'seg-0001.active.jsonl')).writeAsString('payload');
      await File(p.join(syncRoot.path, 'users.json')).writeAsString('{}');
      final transport = FileSyncTransport(remoteSyncRoot: syncRoot.path);

      // Traversal and separator attempts return null and read nothing.
      expect(await transport.fetchSegmentBytes(streamA1, '../users.json'), isNull);
      expect(await transport.fetchSegmentBytes(streamA1, '..\\users.json'), isNull);
      expect(await transport.fetchSegmentBytes(streamA1, 'a/b'), isNull);
      expect(await transport.fetchSegmentBytes(streamA1, String.fromCharCode(1)), isNull);

      // A simple, real file still reads.
      expect(await transport.fetchSegmentBytes(streamA1, 'seg-0001.active.jsonl'), isNotNull);

      // isSafeSimpleName unit checks.
      expect(FileSyncTransport.isSafeSimpleName('seg-0001.active.jsonl'), isTrue);
      expect(FileSyncTransport.isSafeSimpleName('a..b'), isTrue, reason: 'double dots INSIDE a name are a legal file name');
      expect(FileSyncTransport.isSafeSimpleName('..'), isFalse);
      expect(FileSyncTransport.isSafeSimpleName('.'), isFalse);
      expect(FileSyncTransport.isSafeSimpleName(''), isFalse);
    } finally {
      await temp.delete(recursive: true);
    }
  });
}
