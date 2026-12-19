// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Self-review regressions for the rebuild API: page projections are the
// REAL page v4 format through PageV4Codec (root only in the envelope,
// typed inline segments, canonical decode→encode), and a stream's cached
// position only advances when every new transaction merges.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/page_system/page_v4_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/stream_v3_system/stream_positions.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';

import 'sync_v3_stage4_harness.dart';

void main() {
  test('projection bytes are real page v4: root in envelope only, canonical round trip', () async {
    final tx1 = SyncTransaction(
      streamId: streamA1,
      seq: 1,
      hlcKey: hlc(1700000001010).toKey(),
      parents: const [],
      changes: [
        CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n', props: const {'title': 'Ideas'}),
      ],
    );
    final tx2 = SyncTransaction(
      streamId: streamA1,
      seq: 2,
      hlcKey: hlc(1700000001020).toKey(),
      parents: [tx1.txId],
      changes: [
        CreateBlockChange(
          blockId: 'block-10',
          type: 'paragraph',
          parentId: 'page-1',
          orderKey: 'a',
          content: [
            {'type': 'text', 'text': 'hello'},
          ],
        ),
      ],
    );
    final state = MergeState();
    final engine = SyncV3MergeEngine();
    expect(engine.apply(state, tx1).status, ApplyStatus.applied);
    expect(engine.apply(state, tx2).status, ApplyStatus.applied);

    final rebuilder = ProjectionRebuilder();
    expect(rebuilder.pageRoots(state), ['page-1']);
    final page = rebuilder.rebuildPage(state, 'page-1')!;
    expect(page.rootProps['title'], 'Ideas');

    final bytes = rebuilder.projectionBytes(page);
    final decoded = PageV4Codec.decode(bytes);
    expect(decoded.pageId, 'page-1');
    expect(decoded.props?['title'], 'Ideas');
    expect(decoded.blocks.map((block) => block.id), ['block-10'], reason: 'the page root never appears in blocks');
    expect(decoded.blocks.single.parentId, isNull, reason: 'a direct child of the page root carries a null parent (page v4 §4)');
    expect(decoded.blocks.single.segments!.single.type, 'text');
    expect(decoded.blocks.single.segments!.single.fields['text'], 'hello');
    // Canonical read/write identity (§14).
    expect(PageV4Codec.encode(decoded), orderedEquals(bytes));
  });

  test('rebuilder keeps the position when a transaction cannot merge; a rebuild with the causality fixed advances', () async {
    final keys = await crypto.generateEd25519KeyPair();
    const codec = SegmentCodec();

    Future<VerifiedSegment> verify(StreamId stream, List<SyncTransaction> txs) async {
      final writer = SegmentOwnerWriter(streamId: stream, segmentId: 'seg-0001', privateKeyBase64Url: keys.privateKeyBase64Url, crypto: crypto);
      var bytes = <int>[];
      for (final tx in txs) {
        bytes = await writer.append(tx);
      }
      final result = await codec.readAndVerify(
        bytes,
        SegmentReadRequest(streamId: stream, segmentId: 'seg-0001', publicKeyBase64Url: keys.publicKeyBase64Url, sealedFile: false),
        crypto,
      );
      return (result as SegmentReadValid).segment;
    }

    final txA1 = SyncTransaction(
      streamId: streamA1,
      seq: 1,
      hlcKey: hlc(1700000001010).toKey(),
      parents: const [],
      changes: [
        CreateBlockChange(
          blockId: 'page-1',
          type: 'page',
          parentId: null,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': 'base'},
          ],
        ),
      ],
    );
    final txB1 = SyncTransaction(
      streamId: streamA2,
      seq: 1,
      hlcKey: hlc(1700000002010).toKey(),
      parents: [txA1.txId],
      changes: [
        FieldValueChange(
          blockId: 'page-1',
          field: 'content',
          base: [ValueVersionId(txA1.txId, 0)],
          version: ValueVersionId(TransactionId(streamA2, 1), 0),
          value: [
            {'type': 'text', 'text': 'edit'},
          ],
          policy: 'conflict',
        ),
      ],
    );

    final temp = await Directory.systemTemp.createTemp('noetec-rebuild-');
    try {
      // Only the dependent stream: its transaction cannot merge (missing
      // causal parent), so its position must NOT advance.
      final tracker = StreamPositionTracker();
      final partial = SyncStateRebuilder().rebuild({
        streamA2: [
          await verify(streamA2, [txB1]),
        ],
      }, tracker: tracker);
      expect(partial.tracker.positionOf(streamA2), isNull);
      expect(partial.state.transactions, isEmpty);
      expect(partial.pending.map((tx) => tx.txId), [txB1.txId]);

      // The parent arrives; retry succeeds and advances.
      final tracker2 = StreamPositionTracker();
      final full = SyncStateRebuilder().rebuild({
        streamA2: [
          await verify(streamA2, [txB1]),
        ],
        streamA1: [
          await verify(streamA1, [txA1]),
        ],
      }, tracker: tracker2);
      expect(full.rejections, isEmpty);
      expect(full.tracker.positionOf(streamA1)!.lastVerifiedSeq, 1);
      expect(full.tracker.positionOf(streamA2)!.lastVerifiedSeq, 1);
      expect(full.state.transactions.length, 2);
    } finally {
      await temp.delete(recursive: true);
    }
  });
}
