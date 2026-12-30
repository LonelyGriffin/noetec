// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Derived-index integration checks (decisions-rationale.md §Local writer state and rebuildable index, openspec/reference/sync-transactions-v3.md §10–§11):
// a REAL journal of signed, verified segments rebuilds the REAL SQLite index
// end to end — backlinks, full-text search, property queries, calendar, and
// query/ref occurrences resolve to home blocks; cached remote verification
// positions restore across rebuilds and reject duplicate deliveries; and
// deleting `index.sqlite` changes nothing about writer state (own head,
// durable outbox, unsaved-branch WAL). Runs once with the in-process runner
// and once through a real spawned worker isolate.

import 'dart:async';
import 'dart:io';

import 'package:command_it/command_it.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/index_system/index_store.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/index_system/index_worker.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_record.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/test_fakes.dart';

const userA = '11111111-2222-3333-4444-555555555555';
const dev1 = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
const dev2 = 'bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee';

final streamA1 = StreamId(userA, dev1);
final streamA2 = StreamId(userA, dev2);

final crypto = CryptoServiceImpl();

final tx1 = SyncTransaction(
  streamId: streamA1,
  seq: 1,
  hlcKey: '1700000001010-0001-a1b2c3d4',
  parents: const [],
  changes: [
    CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n', props: const {'title': 'Ideas'}),
    CreateBlockChange(
      blockId: 'task-1',
      type: 'task',
      parentId: 'page-1',
      orderKey: 'a',
      props: const {'status': 'doing', 'start': '2026-12-10'},
      content: const [
        {'type': 'text', 'text': 'do the thing'},
      ],
    ),
    CreateBlockChange(
      blockId: 'para-1',
      type: 'paragraph',
      parentId: 'page-1',
      orderKey: 'b',
      content: const [
        {'type': 'text', 'text': 'hello world'},
        {'type': 'ref', 'target': 'page-1'},
      ],
    ),
  ],
);

final tx2 = SyncTransaction(
  streamId: streamA2,
  seq: 1,
  hlcKey: '1700000002010-0001-a1b2c3d4',
  parents: [tx1.txId],
  changes: [
    CreateBlockChange(
      blockId: 'query-1',
      type: 'query',
      parentId: 'page-1',
      orderKey: 'c',
      props: const {
        'query': {
          'type': 'task',
          'props': {'status': 'doing'},
        },
      },
    ),
  ],
);

/// Signs and verifies one segment through the real segment codec.
Future<VerifiedSegment> verifySegment(({String publicKeyBase64Url, String privateKeyBase64Url}) keys, StreamId stream, List<SyncTransaction> txs) async {
  final writer = SegmentOwnerWriter(streamId: stream, segmentId: 'seg-0001', privateKeyBase64Url: keys.privateKeyBase64Url, crypto: crypto);
  var bytes = <int>[];
  for (final tx in txs) {
    bytes = await writer.append(tx);
  }
  final result = await const SegmentCodec().readAndVerify(
    bytes,
    SegmentReadRequest(streamId: stream, segmentId: 'seg-0001', publicKeyBase64Url: keys.publicKeyBase64Url, sealedFile: false),
    crypto,
  );
  return (result as SegmentReadValid).segment;
}

/// The shared end-to-end scenario.
Future<void> runEndToEnd({required bool workerIsolate}) async {
  final tempDir = await Directory.systemTemp.createTemp('noetec-index-system-');
  final vaultRoot = p.join(tempDir.path, 'vault');
  await Directory(vaultRoot).create(recursive: true);

  // Irreplaceable writer state + an unfinished branch, to prove later that
  // index deletion never touches them.
  final writerStatePath = WriterStateStore.stateFilePathFor(vaultRoot);
  final writer = WriterStateStore.create(stateFilePath: writerStatePath, deviceId: dev1, userId: userA, activeSegmentId: 'seg-0001');
  writer.beginPublication(transaction: tx1, exactBytes: canonicalJson.encode(tx1.toJson()), affectedBlockIds: const ['page-1', 'task-1', 'para-1']);
  writer.saveBranch(BranchWalRecord(branchId: 'branch-1', base: const [], current: const [], createdBlockIds: {'created-1'}));
  writer.close();

  final keys = await crypto.generateEd25519KeyPair();
  final segments = {
    streamA1: [
      await verifySegment(keys, streamA1, [tx1]),
    ],
    streamA2: [
      await verifySegment(keys, streamA2, [tx2]),
    ],
  };

  final index = IndexSystem(runnerFactory: workerIsolate ? null : () => InlineIndexRunner(), spawnWorkerIsolate: workerIsolate);
  try {
    await index.openForVault(vaultRoot);
    expect(index.status.value, IndexSystemStatus.ready);
    expect(p.basename(index.indexFilePath!), 'index.sqlite');
    expect(p.split(index.indexFilePath!).contains('cache'), isTrue);

    // Full rebuild from the journal.
    final summary = await index.rebuildFromJournal(segmentsByStream: segments);
    expect(summary.appliedTransactions, 2);
    expect(summary.pendingTransactions, 0);
    expect(summary.rejections, isEmpty);
    expect(summary.blockCount, 4);

    // Backlinks by ID.
    final backlinks = await index.backlinks('page-1');
    expect(backlinks.map((link) => link.sourceBlockId), ['para-1']);
    expect(backlinks.single.kind, 'inline-ref');

    // Full-text search over displayed content.
    final hits = await index.search('hello');
    expect(hits.single.blockId, 'para-1');

    // Property queries over built-in/user props.
    final tasks = await index.queryBlocks(const BlockQuery(type: 'task', props: {'status': 'doing'}));
    expect(tasks.map((hit) => hit.blockId), ['task-1']);
    expect((await index.queryBlocks(const BlockQuery(props: {'status': 'done'}))), isEmpty);

    // Calendar over explicit date props.
    final calendar = await index.calendarEntries(from: '2026-12-01', to: '2026-12-31');
    expect(calendar.map((entry) => entry.blockId), ['task-1']);
    expect(calendar.single.propKey, 'start');

    // Query occurrences are computed and lead to the home block; ref
    // occurrences resolve to the referenced block's home.
    final queryOccurrences = await index.occurrencesOf('query-1');
    expect(queryOccurrences.map((occurrence) => occurrence.homeBlockId), ['task-1']);
    final refOccurrences = await index.occurrencesOf('para-1');
    expect(refOccurrences.single.homeBlockId, 'page-1');

    // Cached remote positions were advanced with the merge: the head is
    // stored as its verified content identity (never a raw file digest).
    final positions = await index.positions();
    expect(positions.map((position) => position.streamId), containsAll([streamA1.canonical, streamA2.canonical]));
    expect(positions.every((position) => position.lastVerifiedSeq == 1 && position.segmentId == 'seg-0001' && position.contentHash.length == 64 && position.isActive), isTrue);

    // The watcher recorded the accepted revisions of the processed files.
    final accepted = index.watcher!.acceptedRevisions;
    expect(accepted['$syncStreamsDirName/${streamA1.canonical}/seg-0001.active.jsonl'], isNotNull);
    expect(accepted['$syncStreamsDirName/${streamA2.canonical}/seg-0001.active.jsonl'], isNotNull);

    // A repeat rebuild is idempotent: already-verified deliveries are
    // duplicates, positions do not regress or re-advance.
    final again = await index.rebuildFromJournal(segmentsByStream: segments);
    expect(again.appliedTransactions, 0);
    final positionsAgain = await index.positions();
    expect(positionsAgain.map((position) => position.lastVerifiedSeq), positions.map((position) => position.lastVerifiedSeq));

    // Safe deletion: dropping index.sqlite loses only the disposable cache.
    final indexFile = index.indexFilePath!;
    await index.close();
    IndexStore.deleteIndexFiles(indexFile);
    expect(File(indexFile).existsSync(), isFalse);

    await index.openForVault(vaultRoot);
    final rebuilt = await index.rebuildFromJournal(segmentsByStream: segments);
    expect(rebuilt.appliedTransactions, 2, reason: 'positions were cache-only: after deletion the journal re-applies (accepted rollback risk, §10)');
    expect((await index.search('hello')).single.blockId, 'para-1');
    expect((await index.backlinks('page-1')).single.sourceBlockId, 'para-1');

    // Writer state, outbox, and the unsaved branch are exactly as before.
    final writerAfter = WriterStateStore.open(writerStatePath);
    expect(writerAfter.ownHead.lastSeq, 1);
    expect(writerAfter.pendingPublications().single.seq, 1, reason: 'the durable outbox entry survives index deletion');
    final branches = writerAfter.loadBranches();
    expect(branches.hasFailures, isFalse);
    expect(branches.records.single.branchId, 'branch-1');
    expect(branches.records.single.createdBlockIds, ['created-1'], reason: 'the unsaved branch WAL survives index deletion');
    writerAfter.close();
  } finally {
    await index.dispose();
    await tempDir.delete(recursive: true);
  }
}

void main() {
  test('end-to-end index rebuild and queries (in-process runner)', () => runEndToEnd(workerIsolate: false));

  test('end-to-end index rebuild and queries (real worker isolate)', () => runEndToEnd(workerIsolate: true));

  test('a failed command does not poison the command queue', () async {
    final tempDir = await Directory.systemTemp.createTemp('noetec-index-queue-');
    try {
      final index = IndexSystem(runnerFactory: () => _FlakyIndexRunner());
      await index.openForVault(p.join(tempDir.path, 'vault'));
      expect(index.status.value, IndexSystemStatus.ready);

      await expectLater(index.positions(), throwsA(isA<StateError>()));
      // The very next command still reaches the worker.
      expect(await index.search('anything'), isEmpty);
      expect(await index.positions(), isEmpty);
      await index.dispose();
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('lifecycle calls are serialized: racing open/close never cross-dispose runners', () async {
    final tempDir = await Directory.systemTemp.createTemp('noetec-index-lifecycle-');
    try {
      final rootA = p.join(tempDir.path, 'vault-a');
      final rootB = p.join(tempDir.path, 'vault-b');
      await Directory(rootA).create();
      await Directory(rootB).create();
      final index = IndexSystem(runnerFactory: () => InlineIndexRunner());

      // Two opens and a close race; the LAST queued action wins.
      await Future.wait([index.openForVault(rootA), index.openForVault(rootB)]);
      expect(index.status.value, IndexSystemStatus.ready);
      expect(index.indexFilePath, IndexStore.indexFilePathFor(rootB));

      await Future.wait([index.close(), index.openForVault(rootA)]);
      expect(index.status.value, IndexSystemStatus.ready);
      expect(index.indexFilePath, IndexStore.indexFilePathFor(rootA));
      expect(await index.search('nothing'), isEmpty);
      await index.dispose();
      expect(index.status.value, IndexSystemStatus.unbound);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('a failed binding reports notifiers without uncaught async errors', () async {
    final tempDir = await Directory.systemTemp.createTemp('noetec-index-bind-fail-');
    try {
      final index = IndexSystem(runnerFactory: () => _FailingIndexRunner());
      // No rethrow: the error surfaces through status/lastError only.
      await index.openForVault(p.join(tempDir.path, 'vault'));
      expect(index.status.value, IndexSystemStatus.error);
      expect(index.lastError.value, isNotNull);
      await index.dispose();
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('close is serialized with queued commands: close/dispose wait, new commands fail fast', () async {
    final tempDir = await Directory.systemTemp.createTemp('noetec-index-close-');
    try {
      final vaultRoot = p.join(tempDir.path, 'vault');
      await Directory(vaultRoot).create(recursive: true);
      final runner = _ControlledIndexRunner()..holdSearch = true;
      final index = IndexSystem(runnerFactory: () => runner);
      await index.openForVault(vaultRoot);

      // A slow command is already in flight when close() is requested.
      final pending = index.search('held');
      await pumpEventQueue();
      expect(runner.events, ['open', 'search'], reason: 'the search command has started and is held');
      final closing = index.close();
      await pumpEventQueue();
      expect(runner.events, ['open', 'search']);
      expect(runner.disposed, isFalse, reason: 'close must wait for the in-flight command instead of racing it');

      runner.releaseSearch();
      expect(await pending, isEmpty);
      await closing;
      expect(runner.events, ['open', 'search', 'close', 'dispose'], reason: 'the close command runs after queued commands, dispose after close');
      expect(() => index.search('after close'), throwsA(isA<StateError>()), reason: 'commands requested after close fail fast');

      // Rebind after close works.
      final second = _ControlledIndexRunner();
      final index2 = IndexSystem(runnerFactory: () => second);
      await index2.openForVault(vaultRoot);
      expect(await index2.search('x'), isEmpty);
      expect(second.events, ['open', 'search']);
      await index2.dispose();
      expect(second.disposed, isTrue);
      await index.dispose();
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('a superseded open never exposes its runner or reopens the command window', () async {
    final tempDir = await Directory.systemTemp.createTemp('noetec-index-supersede-');
    try {
      final rootA = p.join(tempDir.path, 'vault-a');
      final rootB = p.join(tempDir.path, 'vault-b');
      await Directory(rootA).create();
      await Directory(rootB).create();
      final runnerA = _GatedOpenRunner()..holdOpen = true;
      final runnerB = _GatedOpenRunner();
      final runners = [runnerA, runnerB];
      final index = IndexSystem(runnerFactory: () => runners.removeAt(0));

      // open(A) blocks on its runner creation.
      final openA = index.openForVault(rootA);
      await pumpEventQueue();
      expect(runnerA.events, ['open'], reason: 'open(A) is still waiting for its runner');

      // open(B) is requested before A finished: A is superseded.
      final openB = index.openForVault(rootB);
      await pumpEventQueue();
      expect(() => index.search('during rebind'), throwsA(isA<StateError>()), reason: 'the superseded request must not reopen the fail-fast window');

      runnerA.releaseOpen();
      await openA;
      await openB;
      expect(runnerA.disposed, isTrue, reason: 'runner A was never exposed and is disposed by its superseded request');
      expect(index.indexFilePath, IndexStore.indexFilePathFor(rootB));
      expect(runnerB.events, ['open']);
      expect(index.status.value, IndexSystemStatus.ready);
      expect(await index.search('after rebind'), isEmpty);
      await index.dispose();
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('dispose cancels vault subscriptions and disposes notifiers', () async {
    Command.globalExceptionHandler = (_, _) {};
    final tempDir = await Directory.systemTemp.createTemp('noetec-index-dispose-');
    try {
      final vault = createTestVaultSystem();
      final index = IndexSystem(vaultSystem: vault, runnerFactory: () => InlineIndexRunner());
      final created = await vault.createVaultCommand.runAsync((parentPath: tempDir.path, vaultName: 'vault'));
      expect(created, isNotNull);
      await index.ready;
      expect(index.isBound, isTrue);

      await index.dispose();
      expect(index.status.listenerCount, 0);
      expect(index.lastError.listenerCount, 0);
      expect(() => index.status.addListener(() {}), throwsFlutterError);

      final reopened = await vault.createVaultCommand.runAsync((parentPath: tempDir.path, vaultName: 'vault-2'));
      expect(reopened, isNotNull);
      await index.ready;
      expect(index.isBound, isFalse, reason: 'vault events after dispose no longer rebind the index');

      await vault.closeVaultCommand.runAsync();
      vault.dispose();
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('segments with merge failures are not marked accepted (retry stays visible)', () async {
    final tempDir = await Directory.systemTemp.createTemp('noetec-index-accept-');
    try {
      final vaultRoot = p.join(tempDir.path, 'vault');
      await Directory(vaultRoot).create(recursive: true);
      final keys = await crypto.generateEd25519KeyPair();
      final index = IndexSystem(runnerFactory: () => InlineIndexRunner());
      await index.openForVault(vaultRoot);

      // tx2 causally depends on tx1; delivering it alone leaves it pending.
      final orphan = {
        streamA2: [
          await verifySegment(keys, streamA2, [tx2]),
        ],
      };
      final partial = await index.rebuildFromJournal(segmentsByStream: orphan);
      expect(partial.pendingTransactions, 1);
      expect(index.watcher!.acceptedRevisions, isEmpty, reason: 'a segment whose merge is incomplete must stay visible for retry');

      // The missing causality arrives; the full batch merges and is accepted.
      final full = {
        streamA1: [
          await verifySegment(keys, streamA1, [tx1]),
        ],
        streamA2: orphan[streamA2]!,
      };
      final complete = await index.rebuildFromJournal(segmentsByStream: full);
      expect(complete.pendingTransactions, 0);
      expect(index.watcher!.acceptedRevisions['$syncStreamsDirName/${streamA1.canonical}/seg-0001.active.jsonl'], isNotNull);
      expect(index.watcher!.acceptedRevisions['$syncStreamsDirName/${streamA2.canonical}/seg-0001.active.jsonl'], isNotNull);
      await index.dispose();
    } finally {
      await tempDir.delete(recursive: true);
    }
  });
}

/// Fails every command except open/close: lets the binding succeed while
/// making specific commands error, to prove the command queue recovers.
final class _FlakyIndexRunner implements IndexRunner {
  var positionsFailed = false;

  @override
  Future<Object?> send(IndexWorkerCommand command) async {
    if (command is IndexPositionsCommand && !positionsFailed) {
      positionsFailed = true;
      throw StateError('positions boom');
    }
    if (command is IndexPositionsCommand) {
      return <IndexStreamPosition>[];
    }
    if (command is IndexSearchCommand) {
      return <SearchHit>[];
    }
    return null;
  }

  @override
  Future<void> dispose() async {}
}

/// Fails to open entirely, like a worker isolate that never comes up.
final class _FailingIndexRunner implements IndexRunner {
  @override
  Future<Object?> send(IndexWorkerCommand command) async {
    throw StateError('worker unavailable');
  }

  @override
  Future<void> dispose() async {}
}

/// Holds its open command until the test releases it, to model a slow bind
/// that gets superseded by a newer lifecycle request.
final class _GatedOpenRunner implements IndexRunner {
  final events = <String>[];
  var disposed = false;
  var holdOpen = false;
  final _openGate = Completer<Object?>();

  void releaseOpen() {
    _openGate.complete(null);
  }

  @override
  Future<Object?> send(IndexWorkerCommand command) async {
    if (command is IndexOpenCommand) {
      events.add('open');
      return holdOpen ? _openGate.future : null;
    }
    if (command is IndexSearchCommand) {
      return <SearchHit>[];
    }
    if (command is IndexCloseCommand) {
      events.add('close');
      return null;
    }
    return null;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    events.add('dispose');
  }
}

/// Records command order and holds search commands until the test releases
/// them (while [holdSearch] is set), so command/lifecycle serialization is
/// observable.
final class _ControlledIndexRunner implements IndexRunner {
  final events = <String>[];
  var disposed = false;
  var holdSearch = false;
  final _searchGate = Completer<Object?>();

  void releaseSearch() {
    _searchGate.complete(<SearchHit>[]);
  }

  @override
  Future<Object?> send(IndexWorkerCommand command) async {
    if (command is IndexSearchCommand) {
      events.add('search');
      return holdSearch ? _searchGate.future : Future<Object?>.value(<SearchHit>[]);
    }
    if (command is IndexCloseCommand) {
      events.add('close');
      return null;
    }
    events.add('open');
    return null;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    events.add('dispose');
  }
}
