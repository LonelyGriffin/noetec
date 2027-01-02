// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Critical-path tests for the v3 writer state `.noetec/state.sqlite`
// (decisions-rationale.md §Local writer state and rebuildable index, openspec/reference/sync-transactions.md §10, §12). These run
// against a real SQLite database on a real filesystem: restart durability,
// outbox/head atomicity and idempotent retry, recovery between publication
// stages, and the lost-database semantics that force a new device identity.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/systems/persistence_system/writer_state_store.dart';
import 'package:noetec/systems/sync_system/blob_publication.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory tempDir;
  late String statePath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('noetec_writer_state_test');
    statePath = WriterStateStore.stateFilePathFor(p.join(tempDir.path, 'vault'));
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  const codec = SyncTransactionCodec();

  SyncTransaction tx(int seq, {String deviceId = '00000000-6666-4000-8000-00000000000a', List<TxChange> changes = const []}) {
    final stream = StreamId('aaaaaaaa-5555-4000-8000-000000000001', deviceId);
    return SyncTransaction(streamId: stream, seq: seq, hlcKey: '${1000 + seq}-0-a1b2c3d4', changes: changes);
  }

  List<int> txBytes(SyncTransaction transaction) => codec.encode(transaction);

  group('WriterStateStore —', () {
    test('restart keeps durable state: identity, head, pending outbox stage', () {
      final created = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      final bytes = txBytes(tx(1));
      created.beginPublication(transaction: tx(1), exactBytes: bytes, affectedBlockIds: const ['b1']);
      created.markJournalPublished(1, headContentHash: 'aa' * 32, coveredBytes: bytes.length);

      expect(created.ownHead.lastSeq, 1);
      expect(created.ownHead.activeContentHash, 'aa' * 32);
      created.close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      expect(reopened.identity.deviceId, '00000000-6666-4000-8000-00000000000a');
      expect(reopened.identity.userId, 'aaaaaaaa-5555-4000-8000-000000000001');
      expect(reopened.ownHead.lastSeq, 1);
      expect(reopened.ownHead.activeContentHash, 'aa' * 32);
      expect(reopened.ownHead.activeSegmentId, 'seg-1');

      final pending = reopened.pendingPublications();
      expect(pending, hasLength(1));
      expect(pending.single.seq, 1);
      expect(pending.single.stage, PublicationStage.journalPublished);
      expect(pending.single.txBytes, bytes);
      expect(pending.single.affectedBlockIds, ['b1']);
    });

    test('beginPublication advances seq only together with a durable outbox record', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      expect(store.ownHead.lastSeq, 1);
      expect(store.pendingPublications().single.stage, PublicationStage.recorded);

      // A seq that does not follow the durable head is rejected wholesale:
      // no seq advance, no outbox row.
      expect(() => store.beginPublication(transaction: tx(3), exactBytes: txBytes(tx(3)), affectedBlockIds: const ['b1']), throwsWriterState);
      expect(store.ownHead.lastSeq, 1);
      expect(store.pendingPublications(), hasLength(1));

      // A transaction from another stream cannot ride this writer identity.
      expect(
        () => store.beginPublication(
          transaction: tx(2, deviceId: '00000000-6666-4000-8000-00000000000b'),
          exactBytes: txBytes(tx(2, deviceId: '00000000-6666-4000-8000-00000000000b')),
          affectedBlockIds: const ['b1'],
        ),
        throwsWriterState,
      );
      expect(store.ownHead.lastSeq, 1);
    });

    test('retrying a recorded publication is idempotent; conflicting bytes at the same seq are a fork', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      final transaction = tx(1);
      final bytes = txBytes(transaction);
      final first = store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['b1', 'b2']);
      final retried = store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['b2', 'b1']);

      expect(retried.seq, first.seq);
      expect(retried.stage, PublicationStage.recorded);
      expect(store.ownHead.lastSeq, 1, reason: 'the idempotent retry must not advance the seq twice');
      expect(store.pendingPublications(), hasLength(1));

      final diverging = codec.encode(
        SyncTransaction(
          streamId: transaction.streamId,
          seq: 1,
          hlcKey: '9999-0-ffffffff',
          changes: [FieldValueChange(blockId: 'b1', field: 'type', base: const [], version: ValueVersionId(transaction.txId, 0), value: 'task', policy: 'conflict')],
        ),
      );
      expect(() => store.beginPublication(transaction: transaction, exactBytes: diverging, affectedBlockIds: const ['b1']), throwsA(isA<WriterStateForkException>()));
      expect(store.pendingPublications().single.txBytes, bytes);
    });

    test('recovery completes the stage chain; out-of-order completion is rejected', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      final bytes = txBytes(tx(1));
      store.beginPublication(transaction: tx(1), exactBytes: bytes, affectedBlockIds: const ['b1']);
      store.markJournalPublished(1, headContentHash: 'bb' * 32);
      // Simulate a crash after journal publication, before merge application.
      store.close();

      final recovered = WriterStateStore.open(statePath);
      addTearDown(recovered.close);
      final pending = recovered.pendingPublications();
      expect(pending.single.stage, PublicationStage.journalPublished);
      expect(recovered.ownHead.activeContentHash, 'bb' * 32);

      // Completing before merge is not an ordinary success.
      expect(() => recovered.markComplete(1), throwsWriterState);

      recovered.markMergeApplied(1);
      recovered.markComplete(1);
      expect(recovered.pendingPublications(), isEmpty);
      expect(recovered.ownHead.lastSeq, 1, reason: 'the completed seq stays durable; a new save continues at seq 2');

      // Stage repeats are idempotent; stages never move backwards.
      recovered.beginPublication(transaction: tx(2), exactBytes: txBytes(tx(2)), affectedBlockIds: const ['b2']);
      expect(() => recovered.markMergeApplied(2), throwsWriterState, reason: 'stages advance strictly one step: mergeApplied requires journalPublished first');
      recovered.markJournalPublished(2);
      recovered.markMergeApplied(2);
      expect(() => recovered.markJournalPublished(2), throwsWriterState, reason: 'stages never move backwards');
      recovered.markComplete(2);
      expect(recovered.pendingPublications(), isEmpty);
      recovered.close();
    });

    test('a transaction with real changes keeps exact bytes for republishing after a partial write', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      final transaction = SyncTransaction(
        streamId: StreamId('aaaaaaaa-5555-4000-8000-000000000001', '00000000-6666-4000-8000-00000000000a'),
        seq: 1,
        hlcKey: '1001-0-a1b2c3d4',
        changes: [
          CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n', props: const {'title': 'Идеи'}),
          CreateBlockChange(
            blockId: 'b1',
            type: 'paragraph',
            parentId: 'page-1',
            orderKey: 'a',
            content: [
              {'type': 'text', 'text': 'привет'},
            ],
          ),
        ],
      );
      final bytes = txBytes(transaction);
      store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['page-1', 'b1']);
      store.close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      expect(reopened.pendingPublications().single.txBytes, bytes, reason: 'the outbox must reconstruct the exact bytes, not a re-encoded variant');
    });

    test('losing the database forbids continuing the old stream: open fails and recreation starts a new identity', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      store.close();

      // The file (and any WAL companions) is gone — e.g. the user wiped
      // `.noetec` or the device was reset.
      final stateFile = File(statePath);
      final walFile = File('$statePath-wal');
      final shmFile = File('$statePath-shm');
      for (final file in [stateFile, walFile, shmFile]) {
        if (file.existsSync()) file.deleteSync();
      }

      expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateMissingException>()));

      // After a real loss a new database is created with a NEW deviceId
      // supplied by the identity layer; the old stream is not continued.
      final recreated = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000b',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-9',
      );
      addTearDown(recreated.close);
      expect(recreated.identity.deviceId, '00000000-6666-4000-8000-00000000000b');
      expect(recreated.ownHead.lastSeq, 0, reason: 'the new stream starts from seq 1');
      expect(recreated.ownHead.activeContentHash, isNull);
      expect(recreated.pendingPublications(), isEmpty);

      recreated.beginPublication(
        transaction: tx(1, deviceId: '00000000-6666-4000-8000-00000000000b'),
        exactBytes: txBytes(tx(1, deviceId: '00000000-6666-4000-8000-00000000000b')),
        affectedBlockIds: const ['n1'],
      );
      expect(recreated.ownHead.lastSeq, 1);
    });

    test('recreating over an existing writer-state database is refused', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);
      expect(
        () => WriterStateStore.create(
          stateFilePath: statePath,
          deviceId: '00000000-6666-4000-8000-00000000000b',
          userId: 'aaaaaaaa-5555-4000-8000-000000000001',
          activeSegmentId: 'seg-2',
        ),
        throwsStateError,
      );
    });

    test('writer state never lives inside .sync', () {
      expect(
        () => WriterStateStore.create(
          stateFilePath: p.join(tempDir.path, '.sync', 'state.sqlite'),
          deviceId: '00000000-6666-4000-8000-00000000000a',
          userId: 'aaaaaaaa-5555-4000-8000-000000000001',
          activeSegmentId: 'seg-1',
        ),
        throwsArgumentError,
      );
    });

    test('active segment rotation updates durable metadata', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      store.markJournalPublished(1, headContentHash: 'cc' * 32, coveredBytes: 10);
      store.updateActiveSegment(segmentId: 'seg-2', firstSeq: 2);
      store.close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      expect(reopened.ownHead.activeSegmentId, 'seg-2');
      expect(reopened.ownHead.activeFirstSeq, 2);
      expect(reopened.ownHead.activeContentHash, isNull, reason: 'rotation resets the new segment content identity');
    });
  });

  group('WriterStateStore regression —', () {
    test('stages cannot be skipped: recorded → mergeApplied is rejected and keeps the outbox pending', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      expect(() => store.markMergeApplied(1), throwsWriterState, reason: 'journalPublished cannot be skipped');
      expect(store.pendingPublications().single.stage, PublicationStage.recorded);

      // The strict chain still completes normally afterwards.
      store.markJournalPublished(1);
      store.markMergeApplied(1);
      store.markComplete(1);
      expect(store.pendingPublications(), isEmpty);
    });

    test('cross-seq ordering: a later seq cannot outrun an earlier pending publication', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      store.beginPublication(transaction: tx(2), exactBytes: txBytes(tx(2)), affectedBlockIds: const ['b2']);

      expect(() => store.markJournalPublished(2), throwsWriterState, reason: 'seq 1 is still unjournaled');
      expect(() => store.markMergeApplied(2), throwsWriterState);

      store.markJournalPublished(1);
      expect(store.pendingPublications().firstWhere((publication) => publication.seq == 1).stage, PublicationStage.journalPublished);
      store.markJournalPublished(2, headContentHash: 'dd' * 32);
      expect(store.ownHead.activeContentHash, 'dd' * 32);

      store.markMergeApplied(1);
      store.markMergeApplied(2);

      // Completion happens in seq order.
      expect(() => store.markComplete(2), throwsWriterState, reason: 'seq 1 is still unfinished');
      store.markComplete(1);
      store.markComplete(2);
      expect(store.pendingPublications(), isEmpty);
    });

    test('segment rotation is refused while any publication is still unjournaled', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      expect(() => store.updateActiveSegment(segmentId: 'seg-2', firstSeq: 2), throwsWriterState, reason: 'recovery would republish old bytes into the new segment context');
      expect(store.ownHead.activeSegmentId, 'seg-1');

      store.markJournalPublished(1);
      store.updateActiveSegment(segmentId: 'seg-2', firstSeq: 2);
      expect(store.ownHead.activeSegmentId, 'seg-2');
    });

    test('markComplete of an unknown or future seq is an error; a completed seq stays idempotent', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      expect(() => store.markComplete(1), throwsWriterState, reason: 'nothing was ever recorded for seq 1');

      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      store.markJournalPublished(1);
      store.markMergeApplied(1);
      store.markComplete(1);
      expect(() => store.markComplete(1), returnsNormally, reason: 'repeating a completed seq is a no-op');
      expect(() => store.markComplete(5), throwsWriterState, reason: 'seq 5 was never recorded');
    });

    test('an idempotent retry with a different affected set is a fork', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      final transaction = tx(1);
      final bytes = txBytes(transaction);
      store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['b1']);

      expect(
        () => store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['b1', 'b2']),
        throwsA(isA<WriterStateForkException>()),
        reason: 'the retry would skip derived-state updates for blocks the original save covered',
      );
      expect(store.pendingPublications().single.affectedBlockIds, ['b1']);

      // The identical retry still succeeds.
      final retried = store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['b1']);
      expect(retried.stage, PublicationStage.recorded);
    });

    test('repeating journalPublished with a different head is a fork; identical parameters stay idempotent', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      store.markJournalPublished(1, headContentHash: 'aa' * 32, coveredBytes: 42);
      expect(store.ownHead.activeContentHash, 'aa' * 32);
      expect(store.ownHead.activeCoveredBytes, 42);

      expect(() => store.markJournalPublished(1, headContentHash: 'bb' * 32), throwsA(isA<WriterStateForkException>()));
      expect(() => store.markJournalPublished(1, coveredBytes: 43), throwsA(isA<WriterStateForkException>()));
      expect(store.ownHead.activeContentHash, 'aa' * 32);
      expect(store.ownHead.activeCoveredBytes, 42);

      // Identical parameters and parameter-less repeats are no-ops.
      store.markJournalPublished(1, headContentHash: 'aa' * 32, coveredBytes: 42);
      store.markJournalPublished(1);
      expect(store.ownHead.activeContentHash, 'aa' * 32);
    });

    test('an unusable database file is typed distinctly from a missing one', () async {
      // Zero-byte file: exists, but no writer-state schema.
      File(statePath).createSync(recursive: true);
      expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateUnusableException>()));

      // Not a database at all.
      await File(statePath).writeAsString('this is not sqlite');
      expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateUnusableException>()));

      // A valid SQLite database that never had the writer-state schema.
      File(statePath).deleteSync();
      final foreign = sqlite3.open(statePath)..execute('CREATE TABLE something_else (id INTEGER)');
      foreign.close();
      expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateUnusableException>()));

      // A nonzero marker and missing required tables.
      final partial = sqlite3.open(statePath)..execute('PRAGMA user_version = 1');
      partial.close();
      expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateUnusableException>()));

      // Missing file stays a different, earlier decision point.
      File(statePath).deleteSync();
      expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateMissingException>()));
    });

    test('malformed identity meta fails at open as WriterStateException, not a raw FormatException', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      store.close();

      final raw = sqlite3.open(statePath)..execute("UPDATE meta SET value = 'not-a-number' WHERE key = 'created_at_ms'");
      raw.close();

      expect(() => WriterStateStore.open(statePath), throwsWriterState);
    });

    test('completed transactions keep exact bytes for active-segment reconstruction; rotation clears them', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      final first = tx(1);
      final second = SyncTransaction(
        streamId: first.streamId,
        seq: 2,
        hlcKey: '1002-0-a1b2c3d4',
        changes: [CreateBlockChange(blockId: 'b2', type: 'task', parentId: 'page-1', orderKey: 'b')],
      );

      store.beginPublication(transaction: first, exactBytes: txBytes(first), affectedBlockIds: const ['b1']);
      store.markJournalPublished(1, headContentHash: 'aa' * 32);
      store.markMergeApplied(1);
      store.markComplete(1);
      store.beginPublication(transaction: second, exactBytes: txBytes(second), affectedBlockIds: const ['b2', 'page-1']);
      store.markJournalPublished(2, headContentHash: 'ab' * 32);
      store.markMergeApplied(2);
      store.markComplete(2);
      expect(store.pendingPublications(), isEmpty, reason: 'completion clears only the outbox');
      store.close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      final entries = reopened.activeSegmentEntries();
      expect(entries.map((entry) => entry.seq), [1, 2]);
      expect(entries[0].txBytes, txBytes(first), reason: 'exact recorded bytes survive completion and restart');
      expect(entries[1].txBytes, txBytes(second));
      expect(entries[0].affectedBlockIds, ['b1']);
      expect(entries[1].affectedBlockIds, ['b2', 'page-1']);

      // SegmentOwnerWriter.reconstruct rebuilds the covered prefix from these
      // entries: concatenated exact bytes are the segment content.
      final prefix = [...entries[0].txBytes, ...entries[1].txBytes];
      expect(prefix.length, entries[0].txBytes.length + entries[1].txBytes.length);

      reopened.updateActiveSegment(segmentId: 'seg-2', firstSeq: 3);
      expect(reopened.activeSegmentEntries(), isEmpty, reason: 'rotation drops the sealed segment’s reconstruction entries');
    });

    test('an idempotent retry also verifies the active entry; a divergent one is a fork', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      final transaction = tx(1);
      final bytes = txBytes(transaction);
      store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['b1']);

      sqlite3.open(statePath)
        ..execute("UPDATE active_entries SET affected_set = '[\"b1\",\"b9\"]' WHERE seq = 1")
        ..close();
      expect(
        () => store.beginPublication(transaction: transaction, exactBytes: bytes, affectedBlockIds: const ['b1']),
        throwsA(isA<WriterStateForkException>()),
        reason: 'the active entry must agree with the retry, or reconstruction would use different bytes than the outbox',
      );
    });

    test('repeating journalPublished fills in previously omitted head parameters', () {
      final store = WriterStateStore.create(
        stateFilePath: statePath,
        deviceId: '00000000-6666-4000-8000-00000000000a',
        userId: 'aaaaaaaa-5555-4000-8000-000000000001',
        activeSegmentId: 'seg-1',
      );
      addTearDown(store.close);

      store.beginPublication(transaction: tx(1), exactBytes: txBytes(tx(1)), affectedBlockIds: const ['b1']);
      store.markJournalPublished(1);
      expect(store.ownHead.activeContentHash, isNull);

      store.markJournalPublished(1, headContentHash: 'aa' * 32, coveredBytes: 7);
      expect(store.ownHead.activeContentHash, 'aa' * 32);
      expect(store.ownHead.activeCoveredBytes, 7);

      // A contradicting repeat is still a fork; an identical repeat is a no-op.
      expect(() => store.markJournalPublished(1, headContentHash: 'bb' * 32), throwsA(isA<WriterStateForkException>()));
      store.markJournalPublished(1, headContentHash: 'aa' * 32, coveredBytes: 7);
      expect(store.ownHead.activeContentHash, 'aa' * 32);
      expect(store.ownHead.activeCoveredBytes, 7);
    });
  });

  group('WriterStateStore development schema —', () {
    const deviceId = '00000000-6666-4000-8000-00000000000a';
    const userId = 'aaaaaaaa-5555-4000-8000-000000000001';

    WriterStateStore seedStoreWithPending() {
      for (final suffix in ['', '-wal', '-shm']) {
        final stale = File('$statePath$suffix');
        if (stale.existsSync()) stale.deleteSync();
      }
      final store = WriterStateStore.create(stateFilePath: statePath, deviceId: deviceId, userId: userId, activeSegmentId: 'seg-0001');
      final first = tx(1);
      store.beginPublication(transaction: first, exactBytes: txBytes(first), affectedBlockIds: const ['b1']);
      return store;
    }

    test('rejects nonzero markers without modifying user_version, schema or rows', () {
      for (final version in [1, 2, 3, 4, 5, 999]) {
        for (final suffix in ['', '-wal', '-shm']) {
          final stale = File('$statePath$suffix');
          if (stale.existsSync()) stale.deleteSync();
        }
        final seeded = seedStoreWithPending();
        seeded.close();
        final setup = sqlite3.open(statePath);
        if (version < 4) {
          setup.execute('ALTER TABLE outbox DROP COLUMN required_blobs');
        }
        setup.execute('PRAGMA user_version = $version;');
        setup.close();

        final beforeBytes = File(statePath).readAsBytesSync();
        expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateUnusableException>()), reason: 'v$version must be rejected without migration');

        final raw = sqlite3.open(statePath);
        expect(raw.select('PRAGMA user_version;').first.columnAt(0), version);
        expect(raw.select('SELECT seq, stage, affected_set FROM outbox').single, {'seq': 1, 'stage': 'recorded', 'affected_set': '["b1"]'});
        expect(raw.select('SELECT seq FROM active_entries').single['seq'], 1);
        if (version < 4) {
          expect(raw.select('PRAGMA table_info(outbox);').map((row) => row['name']), isNot(contains('required_blobs')));
        }
        raw.close();
        expect(File(statePath).readAsBytesSync(), beforeBytes, reason: 'rejecting v$version must not rewrite the database file');
      }
    });

    test('validates exact same-zero tables and constraints without modifying the database', () {
      final corruptions = <String, String>{
        'meta': 'CREATE TABLE meta (key TEXT, value TEXT NOT NULL)',
        'active_entries': 'CREATE TABLE active_entries (seq INTEGER PRIMARY KEY, tx_bytes BLOB NOT NULL)',
        'outbox':
            'CREATE TABLE outbox (seq INTEGER PRIMARY KEY CHECK (seq >= 1), tx_bytes BLOB NOT NULL, affected_set TEXT NOT NULL, stage TEXT NOT NULL CHECK (stage IN (\'recorded\', \'journalPublished\', \'mergeApplied\')), updated_at_ms INTEGER NOT NULL, required_blobs TEXT)',
        'branch_created': 'CREATE TABLE branch_created (branch_id TEXT NOT NULL, position INTEGER NOT NULL, block_id TEXT NOT NULL, extra TEXT, PRIMARY KEY (branch_id, position))',
      };
      for (final entry in corruptions.entries) {
        final seeded = seedStoreWithPending();
        seeded.close();
        final db = sqlite3.open(statePath)
          ..execute('DROP TABLE ${entry.key}')
          ..execute(entry.value);
        db.close();

        expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateUnusableException>()), reason: 'malformed same-zero ${entry.key} must be rejected');
        final check = sqlite3.open(statePath);
        expect(check.select('PRAGMA user_version;').first.columnAt(0), WriterStateStore.developmentSchemaMarker);
        if (entry.key != 'outbox') {
          expect(check.select('SELECT seq, stage FROM outbox').single['stage'], 'recorded');
        }
        check.close();
      }
    });

    test('same-zero identity invariant failures preserve pending writer state untouched', () {
      for (final mutation in ['DELETE FROM own_stream', "DELETE FROM meta WHERE key = 'user_id'", "UPDATE meta SET value = '' WHERE key = 'device_id'"]) {
        final seeded = seedStoreWithPending();
        seeded.close();
        final db = sqlite3.open(statePath)..execute(mutation);
        db.close();
        final beforeBytes = File(statePath).readAsBytesSync();

        expect(() => WriterStateStore.open(statePath), throwsA(isA<WriterStateUnusableException>()), reason: mutation);
        final raw = sqlite3.open(statePath);
        expect(raw.select('PRAGMA user_version;').first.columnAt(0), 0);
        expect(raw.select('SELECT seq, stage FROM outbox').single, {'seq': 1, 'stage': 'recorded'});
        expect(raw.select('SELECT seq FROM active_entries').single['seq'], 1);
        raw.close();
        expect(File(statePath).readAsBytesSync(), beforeBytes);
      }
    });

    test('required_blobs roundtrip preserves references and native paths; empty sources default to []', () {
      final store = WriterStateStore.create(stateFilePath: statePath, deviceId: deviceId, userId: userId, activeSegmentId: 'seg-0001');
      final first = tx(1);
      final second = tx(2);
      final reference = BlobReference(algorithm: 'sha256', hash: 'ab' * 32, size: 4, mime: 'text/plain', name: 'note.txt');
      final source = RequiredBlob(reference: reference, sourcePath: p.join(tempDir.path, 'native sources', 'note.txt'));

      final recorded = store.beginPublication(transaction: first, exactBytes: txBytes(first), affectedBlockIds: const ['b1'], requiredBlobs: [source]);
      expect(recorded.requiredBlobs, hasLength(1));
      store.markJournalPublished(1);
      store.beginPublication(transaction: second, exactBytes: txBytes(second), affectedBlockIds: const ['b2']);
      store.close();

      final reopened = WriterStateStore.open(statePath);
      addTearDown(reopened.close);
      final pending = reopened.pendingPublications();
      final restoredBlob = pending.first.requiredBlobs.single;
      expect(restoredBlob.reference.toJson(), reference.toJson());
      expect(restoredBlob.sourcePath, p.join(tempDir.path, 'native sources', 'note.txt'));
      expect(pending.last.requiredBlobs, isEmpty);

      final raw = sqlite3.open(statePath);
      final column = raw.select('PRAGMA table_info(outbox);').singleWhere((row) => row['name'] == 'required_blobs');
      expect(column['notnull'], 1, reason: 'current development databases declare outbox.required_blobs NOT NULL');
      raw.close();
    });

    test('conflicting required_blobs on an idempotent retry is a fork; identical retry succeeds', () {
      final store = seedStoreWithPending();
      addTearDown(store.close);
      final first = tx(1);
      final reference = BlobReference(algorithm: 'sha256', hash: 'ab' * 32, size: 3);
      final sourceA = RequiredBlob(reference: reference, sourcePath: p.join(tempDir.path, 'a.bin'));
      final sourceB = RequiredBlob(reference: reference, sourcePath: p.join(tempDir.path, 'b.bin'));

      store.markJournalPublished(1);
      final retriedEmpty = store.beginPublication(transaction: first, exactBytes: txBytes(first), affectedBlockIds: const ['b1']);
      expect(retriedEmpty.requiredBlobs, isEmpty);

      final withBlob = tx(2);
      store.beginPublication(transaction: withBlob, exactBytes: txBytes(withBlob), affectedBlockIds: const ['b2'], requiredBlobs: [sourceA]);
      expect(
        () => store.beginPublication(transaction: withBlob, exactBytes: txBytes(withBlob), affectedBlockIds: const ['b2'], requiredBlobs: [sourceB]),
        throwsA(isA<WriterStateForkException>()),
      );
      expect(() => store.beginPublication(transaction: withBlob, exactBytes: txBytes(withBlob), affectedBlockIds: const ['b2']), throwsA(isA<WriterStateForkException>()));
      final identical = store.beginPublication(transaction: withBlob, exactBytes: txBytes(withBlob), affectedBlockIds: const ['b2'], requiredBlobs: [sourceA]);
      expect(identical.requiredBlobs.single.sourcePath, sourceA.sourcePath);
      expect(store.pendingPublications().last.requiredBlobs.single.sourcePath, sourceA.sourcePath);
    });

    test('NULL or malformed required_blobs fails reads and retries with WriterStateUnusableException without backfilling', () {
      final store = seedStoreWithPending();
      addTearDown(store.close);
      final first = tx(1);
      final source = RequiredBlob(
        reference: BlobReference(algorithm: 'sha256', hash: 'ab' * 32, size: 3),
        sourcePath: p.join(tempDir.path, 'a.bin'),
      );

      // Simulate a same-zero database whose outbox column incorrectly allows NULL.
      final raw = sqlite3.open(statePath)
        ..execute('ALTER TABLE outbox RENAME TO outbox_old')
        ..execute('''
          CREATE TABLE outbox (
            seq INTEGER PRIMARY KEY CHECK (seq >= 1),
            tx_bytes BLOB NOT NULL,
            affected_set TEXT NOT NULL,
            stage TEXT NOT NULL CHECK (stage IN ('recorded', 'journalPublished', 'mergeApplied')),
            updated_at_ms INTEGER NOT NULL,
            required_blobs TEXT
          )
        ''')
        ..execute('INSERT INTO outbox SELECT * FROM outbox_old')
        ..execute('DROP TABLE outbox_old')
        ..execute('UPDATE outbox SET required_blobs = NULL WHERE seq = 1');
      raw.close();

      expect(() => store.pendingPublications(), throwsA(isA<WriterStateUnusableException>()));
      expect(
        () => store.beginPublication(transaction: first, exactBytes: txBytes(first), affectedBlockIds: const ['b1'], requiredBlobs: [source]),
        throwsA(isA<WriterStateUnusableException>()),
        reason: 'a retry must reject a corrupt NULL row instead of backfilling it',
      );
      final check = sqlite3.open(statePath);
      expect(check.select('SELECT required_blobs FROM outbox WHERE seq = 1').single['required_blobs'], isNull);
      check.close();

      for (final malformed in ['{broken-json', '{}', '[{"sourcePath": "/tmp/a.bin"}]']) {
        final update = sqlite3.open(statePath)..execute('UPDATE outbox SET required_blobs = ? WHERE seq = 1', [malformed]);
        update.close();
        expect(() => store.pendingPublications(), throwsA(isA<WriterStateUnusableException>()), reason: 'malformed JSON $malformed must fail reads');
        expect(
          () => store.beginPublication(transaction: first, exactBytes: txBytes(first), affectedBlockIds: const ['b1'], requiredBlobs: [source]),
          throwsA(isA<WriterStateUnusableException>()),
        );
      }
    });

    test('SQLite read failures after open normalize to WriterStateUnusableException', () {
      final store = seedStoreWithPending();
      final raw = sqlite3.open(statePath)
        ..execute('DROP TABLE active_entries')
        ..execute('DROP TABLE outbox');
      raw.close();
      addTearDown(store.close);

      expect(() => store.activeSegmentEntries(), throwsA(isA<WriterStateUnusableException>()));
      expect(() => store.pendingPublications(), throwsA(isA<WriterStateUnusableException>()));
      expect(() => store.loadBranches(), returnsNormally);
    });
  });
}

final throwsWriterState = throwsA(isA<WriterStateException>());
