// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:logging/logging.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/outbox_segment_publisher.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

/// Local segment rotation and interrupted-rotation recovery (decisions-rationale.md §Journal-only storage and modular monolith,
/// openspec/reference/sync-transactions-v3.md §8–§9). Rotation is local performance policy,
/// never part of the sync wire contract.
final class VaultSegmentRotator {
  VaultSegmentRotator({
    required ICryptoService crypto,
    required SegmentPublisher Function() publisher,
    required String? Function() syncRoot,
    required StreamId? Function() ownStreamId,
    required String? Function() ownPublicKey,
    required String? Function() privateKey,
    required this.rotationThreshold,
  }) : _crypto = crypto,
       _publisher = publisher,
       _syncRoot = syncRoot,
       _ownStreamId = ownStreamId,
       _ownPublicKey = ownPublicKey,
       _privateKey = privateKey;

  static final Logger _log = Logger('VaultSegmentRotator');

  final ICryptoService _crypto;
  final SegmentPublisher Function() _publisher;
  final String? Function() _syncRoot;
  final StreamId? Function() _ownStreamId;
  final String? Function() _ownPublicKey;
  final String? Function() _privateKey;
  final int rotationThreshold;

  /// Completes an interrupted rotation when the sealed copy of the active
  /// segment verifies against the durable own head and the exact reconstructed
  /// bytes of `active_entries`. Covers sealed-only (crash after active removal,
  /// before writer-state advance) and active+sealed twins (crash after finalize,
  /// before active removal). Divergent or unverifiable bytes are left untouched
  /// for the ordinary fork/gap protections.
  Future<void> sweepInterruptedRotation(WriterStateStore store) async {
    final head = store.ownHead;
    if (head.lastSeq == 0) return;
    final streamId = _ownStreamId()!;
    final streamDir = Directory(p.join(_syncRoot()!, syncStreamsDirName, streamId.canonical));
    if (!await streamDir.exists()) return;
    final sealedFile = File(p.join(streamDir.path, sealedSegmentFileName(head.activeSegmentId)));
    final activeFile = File(p.join(streamDir.path, activeSegmentFileName(head.activeSegmentId)));
    if (!await sealedFile.exists()) return;

    const codec = SegmentCodec();
    final sealedBytes = await sealedFile.readAsBytes();
    final sealedRead = await codec.readAndVerify(
      sealedBytes,
      SegmentReadRequest(streamId: streamId, segmentId: head.activeSegmentId, publicKeyBase64Url: _ownPublicKey()!, sealedFile: true),
      _crypto,
    );
    if (sealedRead is! SegmentReadValid) {
      _log.warning('sealed segment of ${head.activeSegmentId} failed verification; leaving rotation state for the ordinary protections');
      return;
    }
    final sealed = sealedRead.segment;
    final matchesHead =
        sealed.firstSeq == head.activeFirstSeq &&
        sealed.lastSeq == head.lastSeq &&
        (head.activeContentHash == null || sealed.contentHash == head.activeContentHash) &&
        (head.activeCoveredBytes == 0 || sealed.coveredBytes == head.activeCoveredBytes);
    if (!matchesHead) {
      _log.warning('sealed segment of ${head.activeSegmentId} contradicts the durable own head; leaving files for the ordinary fork/gap protections');
      return;
    }
    final List<int> expectedBytes;
    try {
      expectedBytes = await OutboxSegmentPublisher(store: store, crypto: _crypto, privateKeyBase64Url: _privateKey()!, streamId: streamId).resealBytes();
    } on Object catch (error) {
      _log.warning('cannot reconstruct the active prefix of ${head.activeSegmentId} from writer state ($error); leaving rotation state to the ordinary protections');
      return;
    }
    if (!_bytesEqual(expectedBytes, sealedBytes)) {
      _log.warning('sealed segment of ${head.activeSegmentId} differs from the exact durable reconstruction; leaving rotation state untouched');
      return;
    }

    if (await activeFile.exists()) {
      final activeBytes = await activeFile.readAsBytes();
      final activeRead = await codec.readAndVerify(
        activeBytes,
        SegmentReadRequest(streamId: streamId, segmentId: head.activeSegmentId, publicKeyBase64Url: _ownPublicKey()!, sealedFile: false),
        _crypto,
      );
      if (activeRead is! SegmentReadValid || !_bytesEqual(activeBytes, sealedBytes)) {
        _log.warning('sealed/active twin of ${head.activeSegmentId} carries DIFFERENT content; leaving both files — the fork/gap protections decide');
        return;
      }
      try {
        await activeFile.delete();
        _log.info('removed the superseded active twin of rotated segment ${head.activeSegmentId}');
      } on Object catch (error) {
        _log.warning('failed to remove the superseded active twin ${activeFile.path}', error);
        return;
      }
    }
    if (store.ownHead.activeSegmentId == head.activeSegmentId) {
      store.updateActiveSegment(segmentId: _nextSegmentId(head.activeSegmentId), firstSeq: head.lastSeq + 1);
      _log.info('completed the interrupted rotation of ${head.activeSegmentId} at bind');
    }
  }

  /// Seals the active segment once it reaches the local size threshold.
  Future<void> rotateIfNeeded(WriterStateStore store) async {
    final head = store.ownHead;
    if (head.lastSeq == 0 || head.activeCoveredBytes < rotationThreshold) return;
    await _sealActiveSegment(store);
  }

  /// Publishes the active bytes as sealed without re-signing, removes the
  /// active twin and advances writer state. Rotation is forbidden while a
  /// publication has not reached the journal.
  Future<SegmentPublication?> _sealActiveSegment(WriterStateStore store) async {
    final head = store.ownHead;
    if (head.lastSeq == 0) return null;
    final streamId = _ownStreamId()!;
    final syncRoot = _syncRoot()!;
    final sealedPath = p.join(syncRoot, syncStreamsDirName, streamId.canonical, sealedSegmentFileName(head.activeSegmentId));
    if (await File(sealedPath).exists()) {
      await sweepInterruptedRotation(store);
      return null;
    }
    final segmentPublisher = OutboxSegmentPublisher(store: store, crypto: _crypto, privateKeyBase64Url: _privateKey()!, streamId: streamId);
    final sealed = await segmentPublisher.finalizeAndPublish(publisher: _publisher());
    final activePath = activeSegmentPath(syncRoot, streamId, head.activeSegmentId);
    try {
      final activeFile = File(activePath);
      if (await activeFile.exists()) {
        await activeFile.delete();
      }
    } on Object catch (error) {
      _log.severe('sealed segment ${head.activeSegmentId} but failed to remove the superseded active copy $activePath', error);
    }
    final nextId = _nextSegmentId(head.activeSegmentId);
    store.updateActiveSegment(segmentId: nextId, firstSeq: head.lastSeq + 1);
    _log.info('sealed active segment ${head.activeSegmentId} -> new active $nextId (through seq ${head.lastSeq} at ${sealed.coveredBytes} covered bytes)');
    return sealed;
  }

  static String _nextSegmentId(String segmentId) {
    final match = RegExp(r'^seg-(\d+)$').firstMatch(segmentId);
    if (match == null) {
      throw StateError('active segment id "$segmentId" is not a seg-NNNN id; cannot derive the next segment id');
    }
    final next = int.parse(match.group(1)!) + 1;
    return 'seg-${next.toString().padLeft(4, '0')}';
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
