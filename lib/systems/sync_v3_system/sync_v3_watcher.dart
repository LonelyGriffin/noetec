// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The sync v3 file observer (STORAGE_REDESIGN_PLAN.md этап 4, этап 6
// watcher requirements; spec 03): watches the shared `.sync` area —
// stream segment files and CAS blobs — and reports create / change /
// delete / rename events with content revisions (SHA-256 of the exact
// bytes). The current Markdown-oriented VaultWatcher is not the basis for
// this observer: sync v3 needs segment-level revisions, deletions, and
// renames (active → sealed rotation looks exactly like a rename).
//
// Delivery guarantees are deliberately weak (shared folders are
// untrusted): partial, stale, or out-of-order delivery must not roll back
// merge-state, cached positions, or the source. The observer only REPORTS
// revisions — monotonicity and verification live in the pipeline — and an
// unchanged content digest never re-emits an event, so a stale or
// rewritten-identical file cannot trigger a rollback. Missing or
// unreadable files are ordinary deletions.
//
// Startup recovery sweeps ONLY leftover publisher temp artifacts — files
// matching the IoSegmentPublisher's exact `tmp-<micros>-<pid>-<counter>`
// suffix inside stream directories. Authoritative data is never deleted;
// nothing else is ever touched.

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

/// The kind of a [SyncFileEvent].
enum SyncFileEventKind { created, changed, deleted, renamed }

/// One observed change in the shared sync area. [relativePath] is the
/// sync-relative canonical path (`streams/<stream>/<file>`,
/// `blobs/sha256/<pp>/<hash>`); for [SyncFileEventKind.renamed] events
/// [previousPath] carries the old path.
final class SyncFileEvent {
  SyncFileEvent({required this.kind, required this.relativePath, this.previousPath, this.revision});

  final SyncFileEventKind kind;
  final String relativePath;
  final String? previousPath;

  /// SHA-256 hex of the exact current bytes (absent for deletions and for
  /// renames when the content could not be read).
  final String? revision;

  @override
  String toString() => 'sync file ${kind.name}: ${previousPath == null ? '' : '$previousPath -> '}$relativePath';
}

/// The observable revision of one file: content identity plus mtime/size
/// for cheap change detection. [sha256] may be null while unreadable.
final class FileRevision {
  const FileRevision({required this.modifiedMs, required this.size, this.sha256});

  final int modifiedMs;
  final int size;
  final String? sha256;

  /// A cheap "maybe changed" signal; content equality is always the
  /// digest's job.
  bool sameStamp(FileRevision other) => modifiedMs == other.modifiedMs && size == other.size;
}

/// Scans the sync area. Injectable for tests; the default implementation
/// walks `.sync/streams/*/`, and `.sync/blobs/sha256/*/`.
abstract interface class SyncDirectoryScanner {
  /// Sync-relative path → revision for every observed file.
  Future<Map<String, FileRevision>> scan();
}

/// dart:io scanner over a native vault `.sync` directory. All paths are
/// built with package:path; only [syncRoot] is a native path. Unreadable
/// entries are skipped like absent ones (the observer reports what it can
/// see, never more).
///
/// Steady-state cost: a persistent per-path revision cache makes scans of
/// PROVABLY IMMUTABLE files O(files) `stat` calls — sealed segments and
/// CAS blobs (content-addressed: their NAME is the SHA-256 of their bytes)
/// reuse the cached digest while the (mtime, size) stamp is unchanged; the
/// SHA-256 digest remains the content-identity authority for anything whose
/// stamp moved. MUTABLE files — the active segment and the `state.json`
/// hint — are ALWAYS re-read and re-hashed: an mtime-preserving rewrite of
/// a mutable file must never be silently absorbed. The blob pipeline
/// re-verifies object bytes before an object becomes visible
/// (content-addressed-blobs-v1 §4).
final class IoSyncDirectoryScanner implements SyncDirectoryScanner {
  IoSyncDirectoryScanner({required this.syncRoot});

  final String syncRoot;

  /// The last observed revision per sync-relative path: unchanged-stamp
  /// files reuse the cached digest instead of re-reading every byte each
  /// poll.
  final Map<String, FileRevision> _cache = {};

  @override
  Future<Map<String, FileRevision>> scan() async {
    final result = <String, FileRevision>{};
    Future<void> collect(String nativeDir, String canonicalPrefix, {bool contentAddressed = false}) async {
      final dir = Directory(nativeDir);
      if (!await dir.exists()) return;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.endsWith('.jsonl') && !name.endsWith('.json') && !contentAddressed) continue;
        final canonicalPath = '$canonicalPrefix/$name';
        final revision = await _revisionOf(entity, canonicalPath, contentAddressed: contentAddressed);
        if (revision != null) {
          result[canonicalPath] = revision;
        }
      }
    }

    final streamsRoot = p.join(syncRoot, syncStreamsDirName);
    final streamsDir = Directory(streamsRoot);
    if (await streamsDir.exists()) {
      await for (final entity in streamsDir.list()) {
        if (entity is Directory) {
          await collect(entity.path, '$syncStreamsDirName/${p.basename(entity.path)}');
        }
      }
    }
    // Late CAS deliveries must wake the sync round too: a referenced object
    // arriving after its transaction is a waiting state that resolves only
    // when a round re-requests it. The object name IS its content hash, so
    // the scan costs one stat per object, never a payload read.
    final blobsRoot = p.join(syncRoot, syncBlobsDirName, 'sha256');
    final blobsDir = Directory(blobsRoot);
    if (await blobsDir.exists()) {
      await for (final prefixDir in blobsDir.list()) {
        if (prefixDir is Directory) {
          await collect(prefixDir.path, '$syncBlobsDirName/sha256/${p.basename(prefixDir.path)}', contentAddressed: true);
        }
      }
    }
    // Drop cache entries for paths that no longer exist.
    _cache
      ..removeWhere((path, _) => !result.containsKey(path))
      ..addAll(result);
    return result;
  }

  Future<FileRevision?> _revisionOf(File file, String canonicalPath, {required bool contentAddressed}) async {
    try {
      final stat = await file.stat();
      final name = p.basename(canonicalPath);
      // Digest reuse is restricted to provably immutable files. Mutable
      // files (the active segment, the state.json hint) are re-read and
      // re-hashed on every scan: a same-stamp rewrite must surface as a
      // revision change, never be absorbed by the cache.
      final immutable = contentAddressed || name.endsWith('.sealed.jsonl');
      final cached = immutable ? _cache[canonicalPath] : null;
      if (cached != null && cached.sameStamp(FileRevision(modifiedMs: stat.modified.millisecondsSinceEpoch, size: stat.size))) {
        return cached;
      }
      if (contentAddressed) {
        // Content-addressed object: the file name is the lowercase SHA-256
        // of the exact bytes. Identity without a payload read; the blob
        // pipeline verifies bytes before publication.
        return FileRevision(modifiedMs: stat.modified.millisecondsSinceEpoch, size: stat.size, sha256: isSha256Hex(name) ? name : null);
      }
      final bytes = await file.readAsBytes();
      return FileRevision(modifiedMs: stat.modified.millisecondsSinceEpoch, size: stat.size, sha256: sha256.convert(bytes).toString());
    } on FileSystemException {
      // Unreadable right now: not part of this scan.
      return null;
    }
  }
}

/// The publisher temp-artifact pattern: temp files created next to their
/// target by IoSegmentPublisher carry a `.tmp-<microseconds>-<pid>-<counter>`
/// suffix. Startup recovery removes ONLY files matching this exact pattern
/// inside stream directories — arbitrary deletions are forbidden, and
/// anything else left in the shared area is reported, never removed.
final RegExp publisherTempArtifactPattern = RegExp(r'\.tmp-\d+-\d+-\d+$');

/// Observes the shared sync area and emits revision events. Polling-based:
/// shared-folder sync (Dropbox-style) provides no reliable native watch
/// semantics across platforms, and polling a small `.sync` area is cheap.
class SyncV3Watcher {
  SyncV3Watcher({required this.scanner, this.pollInterval = const Duration(seconds: 5)});

  final SyncDirectoryScanner scanner;
  final Duration pollInterval;

  final StreamController<SyncFileEvent> _controller = StreamController<SyncFileEvent>.broadcast();
  Timer? _timer;
  Map<String, FileRevision> _last = {};
  final Map<String, String> _acceptedRevisions = {};

  /// The last accepted revision per sync-relative path, kept across scans:
  /// a delivery that matches the accepted digest is not re-reported.
  Map<String, String> get acceptedRevisions => Map.unmodifiable(_acceptedRevisions);

  Stream<SyncFileEvent> get events => _controller.stream;

  bool get isRunning => _timer != null;

  /// Records the revision the pipeline accepted for [relativePath], so a
  /// repeated delivery of the same content does not re-emit an event.
  void markAccepted(String relativePath, String sha256) => _acceptedRevisions[relativePath] = sha256;

  void start() {
    if (_timer != null) return;
    // The initial baseline must finish before ANY scan (periodic or
    // manual), or pre-existing files would be reported as created.
    _baselinePending = _guardedBaseline();
    _timer = Timer.periodic(pollInterval, (_) => _scanOnce());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _baselinePending = null;
  }

  /// A baseline attempt that never completes with an error (a failed
  /// baseline keeps the last known state instead of crashing the watcher).
  Future<bool> _guardedBaseline() => _baseline().then((_) => true, onError: (_) => false);

  /// Establishes the baseline without emitting events: everything the
  /// first scan sees is pre-existing state, not a change.
  Future<void> _baseline() async {
    _last = await scanner.scan();
  }

  /// Runs one scan immediately and emits the detected events. The periodic
  /// timer uses the same path; callers may also trigger a refresh manually
  /// (e.g. right after startup recovery). Scans never overlap and never
  /// run before the initial baseline has completed.
  Future<void> scanNow() => _scanOnce();

  Future<bool>? _baselinePending;
  bool _scanning = false;

  Future<void> _scanOnce() async {
    if (_scanning) {
      // A scan (timer or manual) is already in flight.
      return;
    }
    _scanning = true;
    try {
      final baseline = _baselinePending;
      if (baseline != null) {
        final established = await baseline;
        if (!established) {
          // Baseline failed: retry a fresh baseline on the next scan
          // instead of treating everything as newly created.
          _baselinePending = _guardedBaseline();
          return;
        }
        _baselinePending = null;
      }
      Map<String, FileRevision> current;
      try {
        current = await scanner.scan();
      } on Object {
        // A failed scan is not a deletion storm: keep the last known state.
        return;
      }

      final events = <SyncFileEvent>[];
      final removed = <String, FileRevision>{};
      final added = <String, FileRevision>{};

      for (final entry in _last.entries) {
        final now = current[entry.key];
        if (now == null) {
          removed[entry.key] = entry.value;
          continue;
        }
        final oldDigest = entry.value.sha256;
        final newDigest = now.sha256;
        // Content identity is the digest's job: an mtime-only change (or a
        // stale redelivery with a fresh stamp) is NOT an event. Only when no
        // digest is available does the stamp decide.
        final changed = oldDigest != null && newDigest != null ? oldDigest != newDigest : !now.sameStamp(entry.value);
        if (changed) {
          // A revision the pipeline already accepted is never re-reported:
          // redelivery of accepted content (rewritten with a fresh stamp,
          // or deleted and delivered again) cannot trigger reprocessing or
          // a rollback.
          if (newDigest != null && _acceptedRevisions[entry.key] == newDigest) continue;
          added[entry.key] = now;
        }
      }
      for (final entry in current.entries) {
        if (!_last.containsKey(entry.key)) {
          if (entry.value.sha256 != null && _acceptedRevisions[entry.key] == entry.value.sha256) continue;
          added[entry.key] = entry.value;
        }
      }

      // Rename detection: a removed and an added path with the identical
      // content digest in the same scan is one rename (segment rotation
      // delivers exactly this shape). Greedy one-to-one matching.
      final matchedAdded = <String>{};
      final matchedRemoved = <String>{};
      for (final removedEntry in removed.entries) {
        final oldDigest = removedEntry.value.sha256;
        if (oldDigest == null) continue;
        final match = added.entries.where((candidate) => !matchedAdded.contains(candidate.key) && candidate.value.sha256 == oldDigest).toList();
        if (match.isEmpty) continue;
        matchedAdded.add(match.first.key);
        matchedRemoved.add(removedEntry.key);
        events.add(SyncFileEvent(kind: SyncFileEventKind.renamed, relativePath: match.first.key, previousPath: removedEntry.key, revision: oldDigest));
      }
      for (final entry in removed.entries) {
        if (matchedRemoved.contains(entry.key)) continue;
        events.add(SyncFileEvent(kind: SyncFileEventKind.deleted, relativePath: entry.key));
      }
      for (final entry in added.entries) {
        if (matchedAdded.contains(entry.key)) continue;
        events.add(
          SyncFileEvent(kind: _last.containsKey(entry.key) ? SyncFileEventKind.changed : SyncFileEventKind.created, relativePath: entry.key, revision: entry.value.sha256),
        );
      }

      _last = current;
      for (final event in events) {
        _controller.add(event);
      }
    } finally {
      _scanning = false;
    }
  }

  /// Startup recovery: removes leftover publisher temp files from ALL
  /// stream directories under [syncRoot] (native path), returning the
  /// sync-relative paths swept. Only names matching
  /// [publisherTempArtifactPattern] inside stream directories are
  /// candidates; directories, authoritative segments, and registry files
  /// are never touched, and a deletion failure is reported through
  /// [onError] rather than retried destructively.
  static Future<List<String>> sweepPublisherTempArtifacts(String syncRoot, {void Function(String path, Object error)? onError}) async {
    final swept = <String>[];
    final streamsRoot = Directory(p.join(syncRoot, syncStreamsDirName));
    if (!await streamsRoot.exists()) return swept;
    await for (final streamDir in streamsRoot.list()) {
      if (streamDir is! Directory) continue;
      await for (final entity in streamDir.list()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!publisherTempArtifactPattern.hasMatch(name)) continue;
        try {
          await entity.delete();
          swept.add('$syncStreamsDirName/${p.basename(streamDir.path)}/$name');
        } on Object catch (error) {
          final report = onError ?? (path, _) {};
          report('$syncStreamsDirName/${p.basename(streamDir.path)}/$name', error);
        }
      }
    }
    swept.sort();
    return swept;
  }

  void dispose() {
    stop();
    _controller.close();
  }
}
