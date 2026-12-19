// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Stream discovery and head exchange for sync v3
// (docs/contracts/sync-transactions-v3.md §8, §10, STORAGE_REDESIGN_PLAN.md §4, §8).
// Discovery enumerates the ACTUAL segment files under
// `.sync/streams/<userId>--<deviceId>/` — at most one current active segment
// and any number of immutable sealed ones. `state.json` is a mutable hint:
// it MAY accelerate fetching order but is never proof of integrity,
// freshness, or completeness — only cryptographically verified segment bytes
// and seals are. The same logical model (stream directory + segment files +
// optional hint) maps onto server and P2P transports: a transport only has
// to enumerate stream listings and return exact file bytes.

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';

/// Canonical layout of the shared sync area (plan §4). Canonical paths stay
/// slash-separated on every platform; conversions happen only at the
/// filesystem boundary of a transport.
const String syncStreamsDirName = 'streams';

/// Vault-wide content-addressed blob objects
/// (docs/contracts/content-addressed-blobs-v1.md §2).
const String syncBlobsDirName = 'blobs';

const String stateJsonFileName = 'state.json';

/// One segment file discovered inside a stream directory.
final class DiscoveredSegmentFile {
  DiscoveredSegmentFile({required this.fileName, required this.segmentId, required this.isActive});

  /// The exact file name (`<segmentId>.active.jsonl` or
  /// `<segmentId>.sealed.jsonl`).
  final String fileName;

  /// The segment identity parsed from the file name.
  final String segmentId;

  /// `true` for the current active segment, `false` for an immutable
  /// sealed one.
  final bool isActive;
}

/// The discovery result of one stream directory.
final class StreamDiscovery {
  StreamDiscovery({required this.streamId, required List<DiscoveredSegmentFile> sealed, List<DiscoveredSegmentFile> actives = const []})
    : sealed = List<DiscoveredSegmentFile>.unmodifiable(_sortByFileName(sealed)),
      actives = List<DiscoveredSegmentFile>.unmodifiable(_sortByFileName(actives));

  final StreamId streamId;

  /// Immutable sealed segment files, sorted by file name for a
  /// deterministic fetch order.
  final List<DiscoveredSegmentFile> sealed;

  /// Every file claiming to be the current active segment. At most one is
  /// legal (§8); when [hasActiveConflict] is set, readers MUST NOT pick a
  /// winner — the whole active side is unapplied until the owner resolves
  /// the conflict.
  final List<DiscoveredSegmentFile> actives;

  bool get hasActiveConflict => actives.length > 1;
}

List<DiscoveredSegmentFile> _sortByFileName(List<DiscoveredSegmentFile> files) => [...files]..sort((a, b) => a.fileName.compareTo(b.fileName));

/// `true` when [segmentId] sorts AFTER [headSegmentId] in the writer's
/// `seg-NNNN` sequence (a legal continuation candidate). Unknown shapes sort
/// after everything: the extra read is only a performance cost, never a
/// correctness risk, because the single reader classifies everything it is
/// given. ONE rule shared by the warm bind and the ordinary sync round.
bool segmentIdSortsAfter(String segmentId, String headSegmentId) {
  final match = RegExp(r'^seg-(\d+)$').firstMatch(segmentId);
  final headMatch = RegExp(r'^seg-(\d+)$').firstMatch(headSegmentId);
  if (match == null || headMatch == null) {
    return true;
  }
  return int.parse(match.group(1)!) > int.parse(headMatch.group(1)!);
}

/// The cached-frontier read filter shared by the warm bind
/// (SyncV3System._tryWarmRestore) and the ordinary sync round
/// (SyncPipeline): with [cached] null every file is a candidate (a new
/// stream — the ordinary full read); otherwise only the cached head's
/// segment (any role: growth, spanning finalization, rotation twin) and the
/// segments AFTER it can carry anything that changes the merge outcome, so
/// sealed history below the cached head is never even read. The result may
/// be EMPTY when the mirror lists nothing at/above the frontier — callers
/// pick their own fail-closed fallback. Nothing is weakened for forks and
/// finalization: the head segment itself and every later segment are still
/// verified, and the single VerifiedStreamReader classifies the result.
List<DiscoveredSegmentFile> filterSegmentsAtOrAboveFrontier(List<DiscoveredSegmentFile> files, StreamHeadPosition? cached) {
  if (cached == null) return files;
  return [
    for (final file in files)
      if (file.segmentId == cached.segmentId || segmentIdSortsAfter(file.segmentId, cached.segmentId)) file,
  ];
}

/// Why one stream directory entry was rejected during discovery. Reported
/// with the source; discovery never deletes or repairs anything.
final class DiscoveryRejection {
  DiscoveryRejection({required this.source, required this.reason});

  /// The rejected directory (or file) name.
  final String source;
  final String reason;

  @override
  String toString() => 'discovery rejected $source: $reason';
}

/// The outcome of scanning one shared `.sync` area (or one transport's
/// equivalent listing).
final class SyncDiscoveryResult {
  SyncDiscoveryResult({required List<StreamDiscovery> streams, required List<DiscoveryRejection> rejections})
    : streams = List.unmodifiable(streams),
      rejections = List.unmodifiable(rejections);

  final List<StreamDiscovery> streams;
  final List<DiscoveryRejection> rejections;
}

/// Pure discovery logic over an abstract listing, shared by the file
/// transport and any future server/P2P adapter: [listStreamDirs] returns the
/// names of stream directories (candidates must still parse as stream IDs),
/// [listSegmentFiles] the file names inside one of them. No filesystem
/// access happens here.
class SyncDiscovery {
  const SyncDiscovery();

  static final RegExp _activePattern = RegExp(r'^(.*)\.active\.jsonl$');
  static final RegExp _sealedPattern = RegExp(r'^(.*)\.sealed\.jsonl$');

  /// Classifies one file name; `null` when it is not a segment file.
  DiscoveredSegmentFile? classifyFile(String name) {
    final active = _activePattern.firstMatch(name);
    if (active != null) {
      final segmentId = active.group(1)!;
      if (segmentId.isNotEmpty) {
        return DiscoveredSegmentFile(fileName: name, segmentId: segmentId, isActive: true);
      }
      return null;
    }
    final sealed = _sealedPattern.firstMatch(name);
    if (sealed != null) {
      final segmentId = sealed.group(1)!;
      if (segmentId.isNotEmpty) {
        return DiscoveredSegmentFile(fileName: name, segmentId: segmentId, isActive: false);
      }
    }
    return null;
  }

  /// Builds the discovery result from a raw listing. [listStreamDirs] and
  /// [listSegmentFiles] supply the names; malformed entries become
  /// rejections, never crashes, and the shared area is never modified.
  SyncDiscoveryResult scan({required List<String> Function() listStreamDirs, required List<String> Function(String streamDir) listSegmentFiles}) {
    final streams = <StreamDiscovery>[];
    final rejections = <DiscoveryRejection>[];
    final dirNames = [...listStreamDirs()]..sort();
    for (final dirName in dirNames) {
      final StreamId streamId;
      try {
        streamId = StreamId.parse(dirName);
      } on SyncIdentityException catch (e) {
        rejections.add(DiscoveryRejection(source: dirName, reason: 'not a canonical stream directory name: ${e.message}'));
        continue;
      }
      final actives = <DiscoveredSegmentFile>[];
      final sealed = <DiscoveredSegmentFile>[];
      final fileNames = [...listSegmentFiles(dirName)]..sort();
      for (final name in fileNames) {
        final file = classifyFile(name);
        if (file == null) {
          if (name != stateJsonFileName) {
            rejections.add(DiscoveryRejection(source: '$dirName/$name', reason: 'not a segment file or the state.json hint'));
          }
          continue;
        }
        if (file.isActive) {
          actives.add(file);
        } else {
          sealed.add(file);
        }
      }
      if (actives.length > 1) {
        // More than one active file: a conflict the owner must resolve.
        // Discovery reports every claimant and NEVER picks a winner; the
        // reader suspends the active side of this stream (§8).
        rejections.add(
          DiscoveryRejection(
            source: dirName,
            reason: 'active conflict: ${actives.length} files claim to be the current active segment (${actives.map((file) => file.fileName).join(', ')}); none is applied',
          ),
        );
      }
      streams.add(StreamDiscovery(streamId: streamId, sealed: sealed, actives: actives));
    }
    return SyncDiscoveryResult(streams: streams, rejections: rejections);
  }
}
