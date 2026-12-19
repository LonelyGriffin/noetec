// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Storage history profile (simplified architecture, этап 6): reproducible
// measurements of the production pipeline on a long history — REAL
// Stage7Device / WriterStateStore / segments / seals / merge / warm cache /
// Ed25519 / filesystem, not an abstract benchmark. No checkpoints: bootstrap
// and catch-up are the full verified replay / the cached-frontier catch-up
// of the simplified model.
//
// Run (NOT part of the ordinary `flutter test`, the directory is outside test/):
//
//   flutter test tool/profile/storage_history_profile_test.dart
//
// Scenarios: save cost growth and total build time, `.sync` file/byte sizes,
// structural compactness of merge-state (head values only, causal metadata
// DAG, no full transactions), cold bootstrap of a NEW device against the
// delivered journal, warm restart with counting reads, one ordinary sync
// round (frontier filter: no full sealed-history read), watcher cold/warm
// scan. Methodology and numbers are recorded in
// docs/manual-testing/cases/storage-performance-and-delivery.md.

// ignore_for_file: avoid_print

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_system.dart' show SegmentFileBytesLoader;
import 'package:noetec/systems/sync_v3_system/sync_v3_watcher.dart';
import 'package:path/path.dart' as p;

import '../../test/lib/systems/sync_v3_system/stage7_harness.dart';
import '../../test/lib/systems/sync_v3_system/sync_v3_stage4_harness.dart' show buildRegistries, createVault, dev1, dev2;

const _historySaves = 1200;

/// A convergence fingerprint of a merge-state: SHA-256 of the canonical
/// snapshot bytes.
String _stateFingerprint(MergeState state) => sha256.convert(canonicalJson.encode(state.canonicalSnapshot(includeCoveredMetadata: false))).toString();

Future<String> _welcomeBlockId(Stage7Device dev) async {
  final state = dev.sync.mergeState;
  final pageId = state.blocks.entries
      .firstWhere((entry) => entry.value.type.headKeys.length == 1 && entry.value.type.versions[entry.value.type.headKeys.first]?.value == 'page')
      .key;
  return SyncV3MergeEngine().orderedChildren(state, pageId).single;
}

Future<({int files, int bytes})> _dirStats(String root) async {
  var files = 0;
  var bytes = 0;
  final dir = Directory(root);
  if (!await dir.exists()) return (files: 0, bytes: 0);
  await for (final entity in dir.list(recursive: true)) {
    if (entity is File) {
      files++;
      bytes += (await entity.stat()).size;
    }
  }
  return (files: files, bytes: bytes);
}

Future<void> _appendEdit(Stage7Device dev, String blockId, int seq) async {
  final store = dev.sync.writerState!;
  final streamId = dev.streamId;
  final txId = TransactionId(streamId, store.ownHead.lastSeq + 1);
  final base = dev.sync.captureBase(blockId);
  final changes = SaveTransactionBuilder(schemas: dev.sync.mergeState.schemas).buildChanges(
    txId: txId,
    base: [base],
    current: [
      BlockSaveState(
        blockId: blockId,
        type: 'paragraph',
        content: [
          {'type': 'text', 'text': 'history line $seq: ${'x' * 160}'},
        ],
        parentId: base.parentId,
        orderKey: base.orderKey,
      ),
    ],
  );
  await dev.sync.publishSave(changes: changes, affectedBlockIds: [blockId], txId: txId);
}

/// The structural compactness contract of the simplified merge-state: value
/// records exist only for heads (placement exempt — its tiny structural
/// values back the display fallbacks), covered versions carry causal
/// metadata only, and applied transactions are compact summaries, never the
/// full changes.
void _assertCompactMergeState(MergeState state) {
  for (final block in state.blocks.values) {
    for (final (field, family) in block.families) {
      expect(family.headKeys.every(family.versions.containsKey), isTrue, reason: 'every head holds a value record ($field of ${block.blockId})');
      if (family.evictCoveredValues) {
        expect(family.versions.length, family.headKeys.length, reason: 'only heads hold value records ($field of ${block.blockId})');
      } else {
        expect(family.historical, isEmpty, reason: 'placement never evicts ($field of ${block.blockId})');
      }
    }
  }
  for (final summary in state.transactions.values) {
    expect(summary.changeCount, greaterThan(0));
    expect(summary.contentHash, isNotEmpty);
  }
}

/// A transport wrapper that records every fetched segment file and byte count.
final class _CountingTransport implements SyncTransport {
  _CountingTransport(this._inner);

  final SyncTransport _inner;
  final List<String> fetches = [];
  var fetchedBytes = 0;

  @override
  Future<SyncDiscoveryResult> discoverStreams() => _inner.discoverStreams();

  @override
  Future<List<int>?> fetchSegmentBytes(StreamId stream, String fileName) async {
    final bytes = await _inner.fetchSegmentBytes(stream, fileName);
    if (bytes != null) {
      fetches.add('${stream.canonical}/$fileName');
      fetchedBytes += bytes.length;
    }
    return bytes;
  }

  @override
  Future<Stream<List<int>>?> openBlob(String hash) => _inner.openBlob(hash);
}

Future<void> _settleStartup(Stage7Device device, String expectedFingerprint) async {
  final deadline = DateTime.now().add(const Duration(minutes: 3));
  while (DateTime.now().isBefore(deadline)) {
    if (!device.sync.isSyncRoundRunning && _stateFingerprint(device.sync.mergeState) == expectedFingerprint) {
      final cached = await device.index.loadMergeStateCache();
      if (cached != null && _stateFingerprint(cached) == expectedFingerprint) {
        return;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  final cached = await device.index.loadMergeStateCache();
  throw StateError(
    'startup did not settle for ${device.vaultRootPath}: status=${device.sync.status.value}, '
    'liveMatch=${_stateFingerprint(device.sync.mergeState) == expectedFingerprint}, '
    'cachedMatch=${cached != null && _stateFingerprint(cached) == expectedFingerprint}, '
    'roundRunning=${device.sync.isSyncRoundRunning}, recovery=${device.sync.recoveryError.value}, failures=${device.sync.lastFailures.value}',
  );
}

void main() {
  test('storage history profile: save cost, sizes, compactness, cold/warm/new-device, round, watcher', () async {
    final tempDir = await Directory.systemTemp.createTemp('noetec-storage-profile-');
    final devices = <Stage7Device>[];
    addTearDown(() async {
      for (final dev in devices) {
        await dev.dispose();
      }
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });
    final registries = await buildRegistries();
    final vault = await createVault(Directory(tempDir.path), 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);

    Future<Stage7Device> bindA({SyncTransport Function(String syncRoot)? transportFactory, SegmentFileBytesLoader? segmentFileBytesLoader}) => Stage7Device.bind(
      vault.root,
      isVaultCreation: true,
      user: UserIdentity(userId: userAId, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
      privateKey: registries.ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      transportFactory: transportFactory,
      segmentFileBytesLoader: segmentFileBytesLoader,
    );

    final saveMsAt = <int, double>{};
    double totalSaveMs = 0;

    // ---- Phase 1: build the history, measuring per-save cost --------------
    var devA = await bindA();
    devices.add(devA);
    final blockId = await _welcomeBlockId(devA);
    for (var i = 1; i <= _historySaves; i++) {
      final sw = Stopwatch()..start();
      await _appendEdit(devA, blockId, i);
      sw.stop();
      totalSaveMs += sw.elapsedMicroseconds / 1000.0;
      if (i == 10 || i == 50 || i == 100 || i == 200 || i == 400 || i == 600 || i == 800 || i == 1000 || i == 1200) {
        saveMsAt[i] = sw.elapsedMicroseconds / 1000.0;
      }
    }

    final stats = await _dirStats(devA.syncRootPath);
    final head = devA.sync.writerState!.ownHead;
    final pagesBytes = await _dirStats(p.join(devA.vaultRootPath, 'pages'));
    final segmentFiles = <String>[
      for (final entity in Directory(p.join(devA.syncRootPath, 'streams', devA.streamId.canonical)).listSync())
        if (entity is File) p.basename(entity.path),
    ]..sort();

    // Structural compactness of the simplified merge-state.
    final stateA = devA.sync.mergeState;
    _assertCompactMergeState(stateA);
    var heads = 0;
    var historicalRecords = 0;
    for (final block in stateA.blocks.values) {
      for (final (_, family) in block.families) {
        heads += family.headKeys.length;
        historicalRecords += family.historical.length;
      }
    }
    final fingerprintA = _stateFingerprint(stateA);
    final gapsAfterBuild = devA.sync.historyCoverageGap.value.length;

    // ---- Phase 2: cold bootstrap of a NEW device against the journal ------
    // A genuinely fresh device (new writer state, no warm cache): its bind
    // materializes nothing locally and its first sync rounds fetch, verify,
    // and merge the whole delivered history through the ordinary pipeline.
    final vaultB = await createVault(Directory(tempDir.path), 'vaultB', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final bTransport = _CountingTransport(FileSyncTransport(remoteSyncRoot: devA.syncRootPath));
    var sw = Stopwatch()..start();
    final devB = await Stage7Device.bind(
      vaultB.root,
      user: UserIdentity(userId: userAId, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
      privateKey: registries.ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev2, name: 'Device 2', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      transportFactory: (_) => bTransport,
    );
    devices.add(devB);
    // The timer stops only when the initial sync chain has settled AND the
    // persisted cache matches the live state. This includes post-merge index
    // work, exactly as in the warm-restart measurement below.
    await _settleStartup(devB, fingerprintA);
    sw.stop();
    final newDeviceMs = sw.elapsedMilliseconds;
    final appliedOnBootstrap = devB.sync.mergeState.transactions.length;
    expect(_stateFingerprint(devB.sync.mergeState), fingerprintA, reason: 'the new device converges to the publisher state byte-for-byte');
    expect(devB.sync.writerState!.ownHead.lastSeq, 0, reason: 'a joined device starts its own stream at 0; it never re-publishes the fetched history');

    // ---- Phase 3: warm restart of A with counting reads --------------------
    await devA.dispose();
    devices.remove(devA);
    final localReads = <String>[];
    var localReadBytes = 0;
    Future<List<int>> countingLoader(String path) async {
      final bytes = await File(path).readAsBytes();
      localReads.add(p.basename(path));
      localReadBytes += bytes.length;
      return bytes;
    }

    final aTransport = _CountingTransport(FileSyncTransport(remoteSyncRoot: devA.syncRootPath));
    sw = Stopwatch()..start();
    devA = await bindA(transportFactory: (_) => aTransport, segmentFileBytesLoader: countingLoader);
    devices.add(devA);
    await _settleStartup(devA, fingerprintA);
    sw.stop();
    final warmRestartMs = sw.elapsedMilliseconds;
    expect(_stateFingerprint(devA.sync.mergeState), fingerprintA, reason: 'the warm cache restores exactly the same state');
    expect(localReads.where((name) => name.endsWith('.sealed.jsonl')), isEmpty, reason: 'warm restart never reads sealed history below the cached head');

    // ---- Phase 4: one ordinary sync round on the warm device --------------
    aTransport.fetches.clear();
    aTransport.fetchedBytes = 0;
    sw = Stopwatch()..start();
    // Await a genuinely executed round (the bind's own round may still be
    // in flight; coalesced requests return null and are retried).
    SyncRoundResult? ordinaryRound;
    final roundDeadline = DateTime.now().add(const Duration(seconds: 60));
    while (ordinaryRound == null && DateTime.now().isBefore(roundDeadline)) {
      ordinaryRound = await devA.sync.runSyncRound();
      if (ordinaryRound == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    sw.stop();
    final roundMs = sw.elapsedMilliseconds;
    expect(ordinaryRound, isNotNull);
    expect(ordinaryRound!.appliedTransactions, 0);
    expect(aTransport.fetches.where((name) => name.contains('.sealed.')), isEmpty, reason: 'an ordinary round never re-reads sealed history below the cached head');

    // ---- Phase 5: one save after the warm restart --------------------------
    sw = Stopwatch()..start();
    await _appendEdit(devA, blockId, _historySaves + 1);
    sw.stop();
    final warmSaveMs = sw.elapsedMicroseconds / 1000.0;

    // ---- Phase 6: isolated verified full replay (the real cold path) ------
    final syncRoot = devA.syncRootPath;
    const codec = SegmentCodec();
    Future<Map<StreamId, List<VerifiedSegment>>> loadVerified() async {
      final segments = <StreamId, List<VerifiedSegment>>{};
      final streamsDir = Directory(p.join(syncRoot, 'streams'));
      await for (final dir in streamsDir.list()) {
        if (dir is! Directory) continue;
        final stream = StreamId.parse(p.basename(dir.path));
        final list = <VerifiedSegment>[];
        await for (final file in dir.list()) {
          if (file is! File || !file.path.endsWith('.jsonl')) continue;
          final discovered = const SyncDiscovery().classifyFile(p.basename(file.path));
          if (discovered == null) continue;
          final read = await codec.readAndVerify(
            await file.readAsBytes(),
            SegmentReadRequest(streamId: stream, segmentId: discovered.segmentId, publicKeyBase64Url: registries.ownerKeys.publicKeyBase64Url, sealedFile: !discovered.isActive),
            CryptoServiceImpl(),
          );
          switch (read) {
            case SegmentReadValid(:final segment):
              list.add(segment);
            case SegmentReadInvalid(:final rejection):
              throw StateError('own segment failed verification in profile: $rejection');
          }
        }
        segments[stream] = list;
      }
      return segments;
    }

    final verifiedSegments = await loadVerified();
    // The replay must reproduce the CURRENT state (one more save happened
    // after the warm restart in phase 5).
    final fingerprintCurrent = _stateFingerprint(devA.sync.mergeState);
    sw = Stopwatch()..start();
    final replay = SyncStateRebuilder().materialize(verifiedSegments);
    sw.stop();
    final verifiedReplayMs = sw.elapsedMilliseconds;
    expect(replay.coverageGaps, isEmpty);
    expect(_stateFingerprint(replay.state), fingerprintCurrent, reason: 'full replay reproduces the live state exactly');

    // ---- Phase 7: watcher scan (cold cache, then steady-state warm) -------
    final scanner = IoSyncDirectoryScanner(syncRoot: syncRoot);
    sw = Stopwatch()..start();
    final coldScan = await scanner.scan();
    sw.stop();
    final scanColdMs = sw.elapsedMilliseconds;
    sw = Stopwatch()..start();
    await scanner.scan();
    sw.stop();
    final scanWarmMs = sw.elapsedMilliseconds;

    // ---- Phase 8: save cost vs history at a TINY rotation threshold -------
    // With the incremental index apply the save must not grow with history
    // even when the segment is small: the remaining per-save cost is the
    // re-seal of the bounded active segment (printed honestly below).
    final vaultC = await createVault(Directory(tempDir.path), 'vaultC', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final devC = await Stage7Device.bind(
      vaultC.root,
      isVaultCreation: true,
      user: UserIdentity(userId: userAId, name: 'Owner', publicKey: registries.ownerKeys.publicKeyBase64Url),
      privateKey: registries.ownerKeys.privateKeyBase64Url,
      device: DeviceIdentity(uuid: dev1, name: 'Device 1', createdAt: DateTime(2026), lastHlc: null),
      ownerPublicKey: registries.ownerKeys.publicKeyBase64Url,
      activeSegmentRotationThreshold: 24 * 1024,
    );
    devices.add(devC);
    final blockC = await _welcomeBlockId(devC);
    final smallSaveMs = <int, double>{};
    for (var i = 1; i <= 400; i++) {
      final sw = Stopwatch()..start();
      await _appendEdit(devC, blockC, i);
      sw.stop();
      if (i == 10 || i == 50 || i == 100 || i == 200 || i == 400) {
        smallSaveMs[i] = sw.elapsedMicroseconds / 1000.0;
      }
    }
    // Generous sanity bound (not a timing benchmark): an O(history) save cost
    // would blow far past this at 400 saves of a 24 KiB segment.
    expect(smallSaveMs[400]!, lessThan(250), reason: 'with a bounded segment the save cost must not grow with history');

    // ---- Report -----------------------------------------------------------
    print('');
    print('=== Storage history profile (simplified architecture, current configuration) ===');
    print('host: ${Platform.operatingSystem} ${Platform.operatingSystemVersion.split(',').first}');
    print('history: $_historySaves saves, 1 stream, 1 edited paragraph block (debug JIT `flutter test`)');
    print('');
    print('save cost by history growth (ms):');
    for (final entry in saveMsAt.entries) {
      print('  tx ${entry.key.toString().padLeft(4)}: ${entry.value.toStringAsFixed(2)}');
    }
    print('total build time: ${(totalSaveMs / 1000).toStringAsFixed(1)} s');
    print('one save after warm restart (tx ${_historySaves + 1}): ${warmSaveMs.toStringAsFixed(2)} ms');
    print('');
    print('save cost with a 24 KiB rotation threshold (bounded segment, ms):');
    for (final entry in smallSaveMs.entries) {
      print('  tx ${entry.key.toString().padLeft(4)}: ${entry.value.toStringAsFixed(2)}');
    }
    print('');
    print('.sync area: ${stats.files} files, ${stats.bytes} bytes');
    print('segments of the own stream: ${segmentFiles.join(', ')}');
    print('active head: ${head.activeSegmentId} (head seq ${head.lastSeq}, covered ${head.activeCoveredBytes} bytes)');
    print('pages projections: ${pagesBytes.files} files, ${pagesBytes.bytes} bytes');
    print('');
    print(
      'merge-state compactness: ${stateA.blocks.length} blocks, $heads head value records, '
      '$historicalRecords covered-version metadata records, ${stateA.transactions.length} transaction summaries '
      '(non-head values and full changes: absent by construction)',
    );
    print('journal coverage gaps after build: $gapsAfterBuild');
    print('');
    print(
      'cold bootstrap of a NEW device (bind + its initial round, ${bTransport.fetches.length} segment files fetched, '
      '${bTransport.fetchedBytes} bytes): $newDeviceMs ms ($appliedOnBootstrap tx merged through the ordinary pipeline)',
    );
    print(
      'warm restart (cache hit): $warmRestartMs ms, local segment reads: ${localReads.length} files, $localReadBytes bytes '
      '(${localReads.join(', ')})',
    );
    print(
      'ordinary sync round: $roundMs ms, fetched ${aTransport.fetches.length} segment files '
      '(${aTransport.fetches.join(', ')})',
    );
    print('verified full replay (verify + merge, the real cold path): $verifiedReplayMs ms (${replay.applied} tx applied)');
    print('watcher scan (${coldScan.length} files): cold $scanColdMs ms, warm $scanWarmMs ms');
    print('================================================');
  }, timeout: const Timeout(Duration(minutes: 10)));
}

const userAId = '11111111-2222-3333-4444-555555555555';
