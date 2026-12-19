// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// dart:io implementation of [SegmentPublisher] (docs/contracts/sync-transactions-v3.md
// §9.1): segment bytes are written to a temp file in the TARGET'S OWN
// DIRECTORY — never a shared temp dir, so the final rename stays on one
// filesystem — flushed, and then renamed over the target. The rename is
// atomic where the OS/filesystem supports replacing an existing file
// (POSIX rename(2); Windows MoveFileExW with replace, verified in this
// environment). There is deliberately NO swap/delete fallback: if rename
// cannot replace the target on some platform, publishAtomic FAILS and the
// owner recovers from the durable outbox (§9.1) — the old/new guarantee is
// never traded away for a best-effort move that would leave the target
// path missing or non-atomic.
//
// Failure model: the target is either the previous complete file or the new
// complete file — never missing, truncated, or partially written. A
// non-file target (e.g. a directory at the segment path) is rejected before
// the rename without moving or deleting anything. On any error the temp
// file is removed. Note: directory fsync is not performed, so this does not
// claim power-loss durability beyond what the platform's rename provides;
// the authoritative recovery source is the durable outbox, not the shared
// file. Sweeping leftover temp files at startup is stage 4 work (sync
// pipeline) and is intentionally not implemented here. All paths are built
// with package:path (no separator concatenation).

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

    // Write + flush the complete content before the target is touched.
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

    // Install: same-directory rename, replacing an existing file atomically
    // where the platform supports it. Windows may transiently deny the
    // replace while antivirus/indexer handles the fresh temp file (errno 5/32
    // observed in this environment): a short bounded retry keeps the atomic
    // old/new guarantee without falling back to a non-atomic swap — after the
    // retries the error propagates and the owner recovers from the durable
    // outbox (§9.1), exactly as on any other publish failure.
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
