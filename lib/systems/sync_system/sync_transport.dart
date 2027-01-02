// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Transport-independent synchronization channel (openspec/reference/sync-transactions.md
// §10): ordinary synchronization exchanges
// stream heads, transfers missing valid segments, and incrementally merges
// their transactions. Server and P2P transports use the same logical
// transactions and seals even if their framing differs, so the pipeline
// talks only to [SyncTransport] — the file transport below is one
// implementation, not the protocol.
//
// The shared folder is untrusted (openspec/reference/sync-security.md §1): a transport
// returns exactly the bytes that are stored, missing files yield null, and
// nothing here mutates either side's data. The pipeline verifies every
// returned byte before applying it.

import 'dart:io';

import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/systems/sync_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

/// The read-only side of a synchronization peer.
abstract interface class SyncTransport {
  /// Enumerates the peer's stream directories and segment files.
  Future<SyncDiscoveryResult> discoverStreams();

  /// The exact bytes of one segment file, or null when absent/unreadable.
  /// [fileName] must be a simple file name produced by discovery; anything
  /// else is rejected without touching the filesystem.
  Future<List<int>?> fetchSegmentBytes(StreamId stream, String fileName);

  /// Opens the exact stored bytes of the blob object [hash] (64 lowercase
  /// hex; the current development contract is sha256-only) as an incremental stream, or null when
  /// the object is absent or unreadable. The caller MUST verify size and
  /// hash before the object becomes visible under its content-addressed
  /// name (content-addressed-blobs §4–§5); a reference may legitimately
  /// arrive before its object, which is a waiting state, not an error.
  Future<Stream<List<int>>?> openBlob(String hash);
}

/// A [SyncTransport] that reads another vault's `.sync` area over a shared
/// filesystem (Dropbox-style folder sync, a mounted share, or a second
/// vault directory in tests). All paths are built with package:path and all
/// canonical identity logic (stream IDs, file names) is platform-neutral;
/// only [remoteSyncRoot] is a native path.
final class FileSyncTransport implements SyncTransport {
  FileSyncTransport({required this.remoteSyncRoot, SyncDiscovery? discovery}) : _discovery = discovery ?? const SyncDiscovery();

  /// Native path of the peer vault's `.sync` directory.
  final String remoteSyncRoot;
  final SyncDiscovery _discovery;

  /// A canonical sync-area name is a single path segment: no separators,
  /// no drive letters, no traversal. Discovery only ever produces such
  /// names; this guard rejects everything else BEFORE any filesystem
  /// access so a hostile listing can never steer a read outside
  /// [remoteSyncRoot].
  static bool isSafeSimpleName(String name) {
    if (name.isEmpty || name == '.' || name == '..') return false;
    if (name.contains('\\') || name.contains('/') || name.contains(':')) return false;
    if (p.isAbsolute(name) || p.basename(name) != name) return false;
    for (final unit in name.codeUnits) {
      if (unit < 0x20 || unit == 0x7F) return false;
    }
    return true;
  }

  /// The last line of defense against path traversal: [candidate] must
  /// resolve to a location inside [remoteSyncRoot].
  bool _isWithinRoot(String candidate) {
    final normalizedRoot = p.normalize(p.absolute(remoteSyncRoot));
    final normalizedCandidate = p.normalize(p.absolute(candidate));
    return p.isWithin(normalizedRoot, normalizedCandidate);
  }

  String _streamDir(StreamId stream) => p.join(remoteSyncRoot, syncStreamsDirName, stream.canonical);

  @override
  Future<SyncDiscoveryResult> discoverStreams() async {
    final streamsRoot = Directory(p.join(remoteSyncRoot, syncStreamsDirName));
    List<String> streamDirs() {
      if (!streamsRoot.existsSync()) return const [];
      return [
        for (final entity in streamsRoot.listSync())
          if (entity is Directory) p.basename(entity.path),
      ];
    }

    List<String> segmentFiles(String streamDir) {
      final dir = Directory(p.join(streamsRoot.path, streamDir));
      if (!dir.existsSync()) return const [];
      return [
        for (final entity in dir.listSync())
          if (entity is File) p.basename(entity.path),
      ];
    }

    return _discovery.scan(listStreamDirs: streamDirs, listSegmentFiles: segmentFiles);
  }

  @override
  Future<List<int>?> fetchSegmentBytes(StreamId stream, String fileName) async {
    if (!isSafeSimpleName(fileName)) return null;
    final target = p.join(_streamDir(stream), fileName);
    if (!_isWithinRoot(target)) return null;
    final file = File(target);
    if (!await file.exists()) return null;
    try {
      return await file.readAsBytes();
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<Stream<List<int>>?> openBlob(String hash) async {
    // Only a plain lowercase SHA-256 digest names an object (§2).
    if (!isSha256Hex(hash)) return null;
    final target = p.join(remoteSyncRoot, syncBlobsDirName, BlobReference.sha256Algorithm, hash.substring(0, 2), hash);
    if (!_isWithinRoot(target)) return null;
    if (await FileSystemEntity.type(target) != FileSystemEntityType.file) return null;
    try {
      return File(target).openRead();
    } on FileSystemException {
      return null;
    }
  }
}
