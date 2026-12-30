// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// dart:io implementation of [SegmentPublisher] (openspec/reference/sync-transactions-v3.md §9.1).
// Segment bytes are written to a flushed temp file in the target's own
// directory (same filesystem) and atomically renamed over the target (POSIX
// rename(2), Windows MoveFileExW with replace). There is NO swap/delete
// fallback: if atomic replace fails, the publish fails and the owner recovers
// from the durable outbox rather than leaving a missing or partial target.
//
// Failure model: the target is either the previous complete file or the new
// complete file. Non-file targets are rejected before rename; temp files are
// removed on error. Directory fsync is not performed — the durable outbox,
// not the shared file, is the authoritative recovery source. Startup sweeps
// leftover `.tmp-*` artifacts via SyncAreaWatcher.sweepPublisherTempArtifacts.
// Paths are built with package:path.

import 'dart:io';

import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:path/path.dart' as p;

final class IoSegmentPublisher implements SegmentPublisher {
  IoSegmentPublisher();

  int _counter = 0;

  @override
  Future<void> publishAtomic(String path, List<int> bytes) async {
    final directory = p.dirname(path);
    final baseName = p.basename(path);
    final tempPath = p.join(directory, '$baseName.tmp-${DateTime.now().microsecondsSinceEpoch}-$pid-${_counter++}');
    final temp = File(tempPath);

    try {
      final sink = temp.openWrite();
      try {
        sink.add(bytes);
        await sink.flush();
      } finally {
        await sink.close();
      }
    } catch (_) {
      _deleteBestEffort(temp);
      rethrow;
    }

    // Reject a non-file target (directory, link target, etc.) WITHOUT moving
    // or deleting it: the target path must stay under the owner's control.
    final targetType = await FileSystemEntity.type(path);
    if (targetType != FileSystemEntityType.notFound && targetType != FileSystemEntityType.file) {
      _deleteBestEffort(temp);
      throw FileSystemException('refusing to publish over a non-file target', path);
    }

    // Windows antivirus/indexer handles can transiently deny replacing a
    // fresh file (errno 5/32); bounded retry preserves atomic replace without
    // a non-atomic swap fallback.
    for (var attempt = 0; ; attempt++) {
      try {
        await temp.rename(path);
        return;
      } on FileSystemException catch (error) {
        final transient = error.osError != null && (error.osError!.errorCode == 5 || error.osError!.errorCode == 32);
        if (!transient || attempt >= 4) {
          _deleteBestEffort(temp);
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 20 * (attempt + 1)));
      }
    }
  }

  void _deleteBestEffort(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // Cleanup is best-effort; the publish error that brought us here is
      // the one worth reporting.
    }
  }
}
