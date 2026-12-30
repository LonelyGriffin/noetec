// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Owner side of the sync v3 journal (openspec/reference/sync-transactions-v3.md
// §8–§9, §12 step 3). Appends transactions to the device's active segment,
// publishes via atomic temp+rename [SegmentPublisher], and republishes exact
// bytes recovered from the durable writer-state outbox after a torn write.
// When the active file diverges from the durable outbox prefix, it is resealed
// from the outbox and republished, never patched in place.
//
// Finalization is not a re-sign: sealed publication carries identical bytes
// and signature for the same logical prefix, published under the sealed name
// before the superseded active copy is removed.

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_v3_system/segment_outbox_adapter.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

String sha256HexOf(List<int> bytes) => sha256.convert(bytes).toString();

/// One published segment file: the exact bytes, their raw SHA-256 (a
/// transport/revision digest only), the covered-prefix content identity,
/// and the covered byte count. The content identity is what writer state
/// records as the durable head; the raw digest is only for the state.json
/// discovery hint and watcher bookkeeping.
final class SegmentPublication {
  SegmentPublication({required List<int> bytes, required this.coveredBytes, required this.contentHash}) : bytes = List.unmodifiable(bytes), fileHash = sha256HexOf(bytes);

  final List<int> bytes;
  final int coveredBytes;
  final String contentHash;

  /// Raw SHA-256 of [bytes]; transport/revision use only, never a signing
  /// input or head identity.
  final String fileHash;
}

/// The published active segment file of [streamId] under [syncRoot] (native
/// path of the vault's `.sync` directory).
String activeSegmentPath(String syncRoot, StreamId streamId, String segmentId) => p.join(syncRoot, syncStreamsDirName, streamId.canonical, activeSegmentFileName(segmentId));

class OutboxSegmentPublisher {
  OutboxSegmentPublisher({required this.store, required this.crypto, required this.privateKeyBase64Url, required this.streamId});

  /// The durable writer-state store of the bound vault.
  final WriterStateStore store;

  final ICryptoService crypto;
  final String privateKeyBase64Url;
  final StreamId streamId;

  SegmentOwnerWriter _writerFromState({required int upToSeqExclusive}) {
    final head = store.ownHead;
    final entries = [
      for (final entry in store.activeSegmentEntries())
        if (entry.seq < upToSeqExclusive) segmentOutboxEntryFromActive(entry),
    ];
    return SegmentOwnerWriter(
      streamId: streamId,
      segmentId: head.activeSegmentId,
      privateKeyBase64Url: privateKeyBase64Url,
      crypto: crypto,
      startSeq: head.activeFirstSeq,
      entries: entries,
    );
  }

  SegmentPublication _publicationOf(List<int> bytes, SegmentOwnerWriter writer) =>
      SegmentPublication(bytes: bytes, coveredBytes: writer.coveredBytes, contentHash: writer.contentHash);

  /// Appends [transaction] (already durable in the outbox) to the active
  /// segment and atomically publishes the new file bytes. Returns the exact
  /// published bytes and their content identity.
  Future<SegmentPublication> appendAndPublish(SyncTransaction transaction, {SegmentPublisher? publisher}) async {
    // The outbox already holds the new transaction's exact bytes (one atomic
    // SQL unit with the seq advance), so the segment writer is reconstructed
    // over the prefix BEFORE it and the append adds exactly one line.
    final writer = _writerFromState(upToSeqExclusive: transaction.seq);
    final bytes = await writer.append(transaction);
    final target = activeSegmentPath(_syncRootOf(), streamId, store.ownHead.activeSegmentId);
    await Directory(p.dirname(target)).create(recursive: true);
    await (publisher ?? IoSegmentPublisher()).publishAtomic(target, bytes);
    return _publicationOf(bytes, writer);
  }

  /// Deterministically reseals the durable outbox prefix in memory without
  /// touching the filesystem. Rotation recovery compares these exact bytes
  /// against a sealed twin before completing an interrupted rotation.
  Future<List<int>> resealBytes() async {
    final writer = _writerFromState(upToSeqExclusive: 1 << 62);
    if (writer.isEmpty) {
      throw StateError('cannot reseal the active segment: the durable outbox has no transactions');
    }
    return writer.resealActive();
  }

  /// Republishes the active segment after a torn write or a lost file
  /// (§9.1): the durable outbox prefix is resealed deterministically and
  /// atomically renamed over the damaged file. Returns the republished
  /// bytes and their content identity.
  Future<SegmentPublication> resealAndPublish({SegmentPublisher? publisher}) async {
    final writer = _writerFromState(upToSeqExclusive: 1 << 62);
    if (writer.isEmpty) {
      throw StateError('cannot reseal the active segment: the durable outbox has no transactions');
    }
    final bytes = await writer.resealActive();
    final target = activeSegmentPath(_syncRootOf(), streamId, store.ownHead.activeSegmentId);
    await Directory(p.dirname(target)).create(recursive: true);
    await (publisher ?? IoSegmentPublisher()).publishAtomic(target, bytes);
    return _publicationOf(bytes, writer);
  }

  /// Finalizes the segment: publishes THE SAME bytes and signature as the
  /// current active file (finalization is not a re-sign, never a fork) under
  /// the sealed name. Returns the sealed publication; the caller advances
  /// writer state ([WriterStateStore.updateActiveSegment]) and removes the
  /// superseded active file. An empty active segment MUST NOT rotate (§9).
  Future<SegmentPublication> finalizeAndPublish({SegmentPublisher? publisher}) async {
    final writer = _writerFromState(upToSeqExclusive: 1 << 62);
    if (writer.isEmpty) {
      throw StateError('cannot finalize an empty active segment (§9)');
    }
    final bytes = await writer.finalize();
    final target = p.join(_syncRootOf(), syncStreamsDirName, streamId.canonical, sealedSegmentFileName(store.ownHead.activeSegmentId));
    await Directory(p.dirname(target)).create(recursive: true);
    await (publisher ?? IoSegmentPublisher()).publishAtomic(target, bytes);
    return _publicationOf(bytes, writer);
  }

  String _syncRootOf() {
    // state.sqlite lives at <vault>/.noetec/state.sqlite; the sync root is a
    // sibling branch of the vault root.
    final noetecDir = p.dirname(store.path);
    final vaultRoot = p.dirname(noetecDir);
    return p.join(vaultRoot, '.sync');
  }
}
