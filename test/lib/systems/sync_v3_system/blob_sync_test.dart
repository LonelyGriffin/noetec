// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Blob delivery through real two-folder synchronization
// (docs/contracts/content-addressed-blobs-v1.md §4–§5 and the CAS matrix in
// STORAGE_REDESIGN_PLAN.md §14): a signed transaction may arrive before its
// object — the transaction still applies, the reference is a waiting state,
// and a later round fetches, verifies, and publishes the object. Corrupt and
// short deliveries are rejected without publishing anything or touching the
// source; repeated delivery is idempotent; history keeps older objects
// reachable.

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/blob_sync.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';
import 'package:path/path.dart' as p;

import 'sync_v3_harness.dart';
import 'sync_v3_stage4_harness.dart';

String sha256HexOf(List<int> bytes) => sha256.convert(bytes).toString();

BlobReference referenceFor(List<int> bytes, {String? name}) => BlobReference(algorithm: 'sha256', hash: sha256HexOf(bytes), size: bytes.length, mime: 'image/png', name: name);

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('noetec-blobsync-');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  group('BlobSyncFetcher (unit)', () {
    late Directory localRoot;
    late BlobStore local;
    late Directory remoteRoot;
    late FileSyncTransport transport;

    setUp(() {
      localRoot = Directory(p.join(temp.path, 'local', '.sync'));
      local = BlobStore(syncRoot: localRoot.path);
      remoteRoot = Directory(p.join(temp.path, 'remote', '.sync'));
      transport = FileSyncTransport(remoteSyncRoot: remoteRoot.path);
    });

    Future<void> putRemoteObject(List<int> bytes, {String? underHash}) async {
      final hash = underHash ?? sha256HexOf(bytes);
      final file = File(p.join(remoteRoot.path, 'blobs', 'sha256', hash.substring(0, 2), hash));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    }

    test('pending when absent on the peer, fetched+verified when it appears, idempotent on redelivery', () async {
      final bytes = List<int>.generate(60000, (i) => i % 23);
      final reference = referenceFor(bytes, name: 'diagram.png');

      final first = await BlobSyncFetcher(localStore: local).fetchMissing(transport, [reference]);
      expect(first.pending, [reference]);
      expect(first.fetched, isEmpty);
      expect(first.rejected, isEmpty);
      expect(await local.hasObject(reference.hash), isFalse);

      await putRemoteObject(bytes);
      final second = await BlobSyncFetcher(localStore: local).fetchMissing(transport, [reference]);
      expect(second.fetched, [reference]);
      expect(second.pending, isEmpty);
      expect(await File(local.objectPathFor(reference.hash)).readAsBytes(), bytes);

      final third = await BlobSyncFetcher(localStore: local).fetchMissing(transport, [reference]);
      expect(third.alreadyAvailable, [reference]);
      expect(third.fetched, isEmpty);
    });

    test('corrupt and short deliveries are rejected; the remote source stays untouched', () async {
      final bytes = List<int>.generate(4000, (i) => i % 29);
      final reference = referenceFor(bytes);

      final corrupt = List<int>.of(bytes)..[0] = bytes[0] ^ 0xFF;
      await putRemoteObject(corrupt, underHash: reference.hash);
      final corruptRound = await BlobSyncFetcher(localStore: local).fetchMissing(transport, [reference]);
      expect(corruptRound.rejected.length, 1);
      expect(corruptRound.rejected.single.reference, reference);
      expect(await local.hasObject(reference.hash), isFalse, reason: 'a mismatched object is never published locally');

      await putRemoteObject(bytes.sublist(1), underHash: reference.hash);
      final shortRound = await BlobSyncFetcher(localStore: local).fetchMissing(transport, [reference]);
      expect(shortRound.rejected.length, 1);

      // Neither delivery touched the remote bytes.
      expect(await File(p.join(remoteRoot.path, 'blobs', 'sha256', reference.hash.substring(0, 2), reference.hash)).readAsBytes(), bytes.sublist(1));
    });

    test('references deduplicate by identity regardless of descriptive metadata', () async {
      final bytes = [1, 2, 3];
      await putRemoteObject(bytes);
      final asPng = referenceFor(bytes, name: 'a.png');
      final asPdf = BlobReference(algorithm: 'sha256', hash: asPng.hash, size: 3, mime: 'application/pdf', name: 'b.pdf');
      final outcome = await BlobSyncFetcher(localStore: local).fetchMissing(transport, [asPng, asPdf]);
      expect(outcome.deliveredCount, 1, reason: 'metadata is not identity (§1)');
    });

    test('a transport read error mid-stream is rejected with a reason, not fatal', () async {
      final bytes = List<int>.generate(100000, (i) => i % 31);
      await putRemoteObject(bytes);
      final reference = referenceFor(bytes, name: 'big.bin');
      final failing = _FailingBlobTransport(transport, reference.hash);

      final outcome = await BlobSyncFetcher(localStore: local).fetchMissing(failing, [reference]);
      expect(outcome.rejected.length, 1);
      expect(outcome.rejected.single.reference, reference);
      expect(outcome.rejected.single.reason, contains('simulated transport read failure'));
      expect(await local.hasObject(reference.hash), isFalse, reason: 'a torn read never becomes visible');
    });
  });

  group('through the real sync pipeline (two folders, signed streams)', () {
    late TestVault vaultA;
    late TestVault vaultB;
    late MergeState stateB;
    late StreamPositionTracker trackerB;
    late BlobStore storeB;
    late SyncPipeline bFromA;

    Future<void> setupVaults() async {
      final registries = await buildRegistries();
      vaultA = await createVault(temp, 'vaultA', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      vaultB = await createVault(temp, 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
      stateB = MergeState();
      trackerB = StreamPositionTracker();
      storeB = BlobStore(syncRoot: vaultB.syncRoot);
      bFromA = SyncPipeline(
        crypto: crypto,
        transport: FileSyncTransport(remoteSyncRoot: vaultA.syncRoot),
        ownStreamId: streamA2,
        registries: await loadRegistries(vaultB),
        blobStore: storeB,
      );
    }

    /// A transaction creating [blockId] whose content references [reference].
    SyncTransaction txReferencing(String blockId, BlobReference reference) {
      final factory = TxFactory(userA, dev1);
      return factory.build((changes) {
        changes.create(
          blockId,
          'page',
          content: [
            {'type': 'text', 'text': 'attachment below'},
            {'type': 'blob', ...reference.toJson()},
          ],
        );
      });
    }

    test('reference before object: the transaction applies, the reference waits, a later round delivers it', () async {
      await setupVaults();
      final bytes = List<int>.generate(120000, (i) => (i * 31) % 256);
      final reference = referenceFor(bytes, name: 'photo.png');
      await vaultA.publishActive(streamA1, [txReferencing('page-blob', reference)]);

      // Round 1: no blob on A yet. The signed transaction MUST still apply.
      final round1 = await bFromA.syncOnce(stateB, trackerB);
      expect(round1.failures, isEmpty, reason: round1.failures.map((f) => f.toString()).join('; '));
      expect(round1.appliedTransactions, 1);
      expect(stateB.blocks['page-blob'], isNotNull);
      expect(round1.blobs.pending, [reference], reason: 'a waiting state, not a signature failure (§5)');
      expect(round1.blobs.fetched, isEmpty);
      expect(await storeB.hasObject(reference.hash), isFalse);
      expect(await blobAvailability(storeB, reference), BlobAvailability.pending);

      // The object appears on A; the next round re-requests the pending reference.
      await BlobStore(syncRoot: vaultA.syncRoot).publishFile((await _writeSource(bytes)).path, mime: 'image/png', name: 'photo.png');
      final round2 = await bFromA.syncOnce(stateB, trackerB);
      expect(round2.failures, isEmpty);
      expect(round2.blobs.fetched, [reference]);
      expect(round2.blobs.pending, isEmpty);
      expect(await storeB.hasObject(reference.hash), isTrue);
      expect(await File(storeB.objectPathFor(reference.hash)).readAsBytes(), bytes, reason: 'exact bytes after verification');
      expect(await blobAvailability(storeB, reference), BlobAvailability.available);
    });

    test('corrupt and torn objects on the peer are rejected, never published, and retried', () async {
      await setupVaults();
      final bytes = List<int>.generate(50000, (i) => i % 37);
      final reference = referenceFor(bytes, name: 'big.bin');
      await vaultA.publishActive(streamA1, [txReferencing('page-corrupt', reference)]);

      // Corrupt delivery: right name, wrong bytes (simulates a damaged copy).
      final corrupt = List<int>.of(bytes)..[77] = bytes[77] ^ 0xFF;
      await vaultA.writeFile(BlobStore(syncRoot: vaultA.syncRoot).objectPathFor(reference.hash), corrupt);

      final round1 = await bFromA.syncOnce(stateB, trackerB);
      expect(round1.appliedTransactions, 1, reason: 'the transaction is unaffected by the object problem');
      expect(round1.blobs.rejected.length, 1);
      expect(round1.blobs.rejected.single.reference, reference);
      expect(await storeB.hasObject(reference.hash), isFalse);

      // Torn delivery: truncated bytes.
      await vaultA.writeFile(p.join(vaultA.syncRoot, 'blobs', 'sha256', reference.hash.substring(0, 2), reference.hash), bytes.sublist(0, 40000));
      final round2 = await bFromA.syncOnce(stateB, trackerB);
      expect(round2.blobs.rejected.length, 1, reason: 'short read: size mismatch');
      expect(await storeB.hasObject(reference.hash), isFalse);

      // The owner republishes the correct object; the retried fetch verifies.
      // (The corrupted planting above violated the store's verified-content
      // invariant, so remove it first; a real store never holds unverified
      // bytes under a content-addressed name.)
      await File(BlobStore(syncRoot: vaultA.syncRoot).objectPathFor(reference.hash)).delete();
      await BlobStore(syncRoot: vaultA.syncRoot).publishFile((await _writeSource(bytes)).path);
      final round3 = await bFromA.syncOnce(stateB, trackerB);
      expect(round3.failures, isEmpty);
      expect(round3.blobs.fetched, [reference]);
      expect(await File(storeB.objectPathFor(reference.hash)).readAsBytes(), bytes);
    });

    test('older objects stay reachable while newer attachments arrive (no GC in v1)', () async {
      await setupVaults();
      final firstBytes = List<int>.generate(1000, (i) => i % 41);
      final secondBytes = List<int>.generate(2000, (i) => i % 43);
      final first = referenceFor(firstBytes, name: 'v1.png');
      final second = referenceFor(secondBytes, name: 'v2.png');

      // Two saves on A: v1 then v2. Only the v1 object exists before round 1.
      final factory = TxFactory(userA, dev1);
      await vaultA.publishActive(streamA1, [
        factory.build((changes) {
          changes.create(
            'page-v1',
            'page',
            content: [
              {'type': 'blob', ...first.toJson()},
            ],
          );
        }),
        factory.build((changes) {
          changes.create(
            'page-v2',
            'page',
            content: [
              {'type': 'blob', ...second.toJson()},
            ],
          );
        }),
      ]);
      await BlobStore(syncRoot: vaultA.syncRoot).publishFile((await _writeSource(firstBytes)).path);

      final round1 = await bFromA.syncOnce(stateB, trackerB);
      expect(round1.failures, isEmpty, reason: round1.failures.map((f) => f.toString()).join('; '));
      expect(round1.appliedTransactions, 2);
      expect(round1.blobs.fetched, [first]);
      expect(round1.blobs.pending, [second]);
      expect(await storeB.hasObject(first.hash), isTrue);

      // The newer object arrives; the older one must remain reachable.
      await BlobStore(syncRoot: vaultA.syncRoot).publishFile((await _writeSource(secondBytes)).path);
      final round2 = await bFromA.syncOnce(stateB, trackerB);
      expect(round2.failures, isEmpty);
      expect(round2.blobs.fetched, [second]);
      expect(await storeB.hasObject(first.hash), isTrue, reason: 'historical references keep their objects (§6)');
      expect(await File(storeB.objectPathFor(first.hash)).readAsBytes(), firstBytes);
      expect(await blobAvailability(storeB, first), BlobAvailability.available);
    });

    test('a corrupt local copy is never served; the verified delivery replaces it atomically', () async {
      await setupVaults();
      final bytes = List<int>.generate(60000, (i) => (i * 17) % 256);
      final reference = referenceFor(bytes, name: 'replace.png');
      await vaultA.publishActive(streamA1, [txReferencing('page-replace', reference)]);
      await BlobStore(syncRoot: vaultA.syncRoot).publishFile((await _writeSource(bytes)).path);

      // The untrusted shared folder leaves a corrupt copy under a valid name.
      final planted = List<int>.of(bytes)..[10] = bytes[10] ^ 0xFF;
      await vaultB.writeFile(storeB.objectPathFor(reference.hash), planted);
      expect(await storeB.hasObject(reference.hash), isFalse, reason: 'a corrupt copy does not count as available');
      expect(await storeB.open(reference.hash), isNull, reason: 'and is never served');

      final round = await bFromA.syncOnce(stateB, trackerB);
      expect(round.failures, isEmpty, reason: round.failures.map((f) => f.toString()).join('; '));
      expect(round.blobs.fetched, [reference]);
      expect(await File(storeB.objectPathFor(reference.hash)).readAsBytes(), bytes, reason: 'verified bytes replaced the corrupt copy');
    });

    test('a malformed blob inline in a signed transaction is a reported defect, not a rejected transaction', () async {
      await setupVaults();
      final factory = TxFactory(userA, dev1);
      await vaultA.publishActive(streamA1, [
        factory.build((changes) {
          changes.create(
            'page-defect',
            'page',
            content: [
              {'type': 'blob', 'algorithm': 'sha256', 'hash': 'definitely-not-64-hex', 'size': 5},
            ],
          );
        }),
      ]);

      final round = await bFromA.syncOnce(stateB, trackerB);
      expect(round.failures, isEmpty);
      expect(round.appliedTransactions, 1);
      expect(round.blobs.defects.length, 1);
      expect(round.blobs.defects.single, contains('definitely-not-64-hex'));
      expect(round.blobs.pending, isEmpty, reason: 'a malformed reference names no object to wait for (§3)');
    });
  });
}

Future<File> _writeSource(List<int> bytes) async {
  // Sources land outside either vault: publishing reads them but the sync
  // transport only ever sees `.sync`.
  final dir = await Directory.systemTemp.createTemp('noetec-blobsrc-');
  final file = File(p.join(dir.path, 'source.bin'));
  await file.writeAsBytes(bytes);
  return file;
}

/// Delegating transport that fails the read of one blob mid-stream, after
/// the first chunk: exercises the IO-error boundary of delivery.
final class _FailingBlobTransport implements SyncTransport {
  _FailingBlobTransport(this._inner, this._failingHash);

  final SyncTransport _inner;
  final String _failingHash;

  @override
  Future<SyncDiscoveryResult> discoverStreams() => _inner.discoverStreams();

  @override
  Future<List<int>?> fetchSegmentBytes(StreamId stream, String fileName) => _inner.fetchSegmentBytes(stream, fileName);

  @override
  Future<Stream<List<int>>?> openBlob(String hash) async {
    final stream = await _inner.openBlob(hash);
    if (stream == null || hash != _failingHash) {
      return stream;
    }
    return _failAfterFirstChunk(stream);
  }

  Stream<List<int>> _failAfterFirstChunk(Stream<List<int>> stream) async* {
    await for (final chunk in stream) {
      yield chunk;
      break;
    }
    throw const FileSystemException('simulated transport read failure');
  }
}
