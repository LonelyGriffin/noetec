// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/blob_publication.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/outbox_segment_publisher.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

/// Internal publication stages of [VaultWriter] (§12): the required-blob
/// guard, journal publication, and crash-interrupted recovery continuation.
/// The writer owns sequencing, merge-state and serialization.
final class VaultPublicationCoordinator {
  VaultPublicationCoordinator({
    required ICryptoService crypto,
    required SegmentPublisher Function() publisher,
    required String? Function() privateKey,
    required StreamId? Function() ownStreamId,
    required BlobStore? Function() blobStore,
    required Future<void> Function(WriterStateStore store, SyncTransaction tx) mergeAndIndex,
  }) : _crypto = crypto,
       _publisher = publisher,
       _privateKey = privateKey,
       _ownStreamId = ownStreamId,
       _blobStore = blobStore,
       _mergeAndIndex = mergeAndIndex;

  static final Logger _log = Logger('VaultPublicationCoordinator');

  final ICryptoService _crypto;
  final SegmentPublisher Function() _publisher;
  final String? Function() _privateKey;
  final StreamId? Function() _ownStreamId;
  final BlobStore? Function() _blobStore;
  final Future<void> Function(WriterStateStore store, SyncTransaction tx) _mergeAndIndex;

  /// Verifies and publishes every missing required CAS object from its durable
  /// native source path before any journal publication may run. Any missing
  /// source fails with [BlobPublicationException] before journal publication.
  Future<void> ensureRequiredBlobsPublished(
    SyncTransaction tx,
    List<RequiredBlob> durableBlobs, {
    List<RequiredBlob> liveBlobs = const [],
    List<BlobReference>? requiredRefs,
  }) async {
    final refs = requiredRefs ?? BlobPublicationCoordinator.requiredOf(tx);
    if (refs.isEmpty) return;
    final blobStore = _blobStore()!;
    final byIdentity = <String, RequiredBlob>{for (final blob in durableBlobs) blob.identityKey: blob, for (final blob in liveBlobs) blob.identityKey: blob};
    final toPublish = <RequiredBlob>[];
    final unpublished = <RequiredBlob>[];
    for (final ref in refs) {
      if (await blobStore.hasObject(ref.hash)) continue;
      final required = byIdentity[ref.identityKey];
      if (required == null || required.sourcePath.isEmpty) {
        unpublished.add(RequiredBlob(reference: ref, sourcePath: ''));
      } else {
        toPublish.add(required);
      }
    }
    await BlobPublicationCoordinator(store: blobStore).publishRequired(toPublish);
    if (unpublished.isNotEmpty) {
      throw BlobPublicationException(unpublished);
    }
  }

  /// Appends and atomically publishes the transaction into the active segment,
  /// then records the journalPublished head and the state.json hint.
  Future<void> appendAndPublish(WriterStateStore store, SyncTransaction tx) async {
    final published = await OutboxSegmentPublisher(
      store: store,
      crypto: _crypto,
      privateKeyBase64Url: _privateKey()!,
      streamId: _ownStreamId()!,
    ).appendAndPublish(tx, publisher: _publisher());
    store.markJournalPublished(tx.seq, headContentHash: published.contentHash, coveredBytes: published.coveredBytes);
    await _writeStateHint(store, published.fileHash);
  }

  /// Continues CAS → journal → merge/index → complete from the durable stage.
  Future<void> continuePublication(WriterStateStore store, PendingPublication pending) async {
    final tx = const SyncTransactionCodec().decode(pending.txBytes);
    if (pending.stage.index < PublicationStage.journalPublished.index) {
      await ensureRequiredBlobsPublished(tx, pending.requiredBlobs);
      final republished = await OutboxSegmentPublisher(
        store: store,
        crypto: _crypto,
        privateKeyBase64Url: _privateKey()!,
        streamId: _ownStreamId()!,
      ).resealAndPublish(publisher: _publisher());
      store.markJournalPublished(pending.seq, headContentHash: republished.contentHash, coveredBytes: republished.coveredBytes);
    }
    if (pending.stage.index < PublicationStage.mergeApplied.index) {
      await _mergeAndIndex(store, tx);
      store.markMergeApplied(pending.seq);
    }
    store.markComplete(pending.seq);
  }

  Future<void> mergeAndIndex(WriterStateStore store, SyncTransaction tx) => _mergeAndIndex(store, tx);

  Future<void> _writeStateHint(WriterStateStore store, String headHash) async {
    final streamId = _ownStreamId()!;
    try {
      final syncRoot = p.join(p.dirname(p.dirname(store.path)), '.sync');
      final dir = Directory(p.join(syncRoot, syncStreamsDirName, streamId.canonical));
      await dir.create(recursive: true);
      final head = store.ownHead;
      final hint = <String, Object?>{'stream': streamId.canonical, 'lastSeq': head.lastSeq, 'headHash': headHash, 'headFile': activeSegmentFileName(head.activeSegmentId)};
      final file = File(p.join(dir.path, stateJsonFileName));
      await file.writeAsString(jsonEncode(hint), flush: true);
    } on Object catch (error) {
      _log.fine('failed to write state.json hint: $error');
    }
  }
}
