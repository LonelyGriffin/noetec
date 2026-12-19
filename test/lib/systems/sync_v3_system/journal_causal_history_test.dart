// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/journal_causal_history.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/merge_state_codec.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

import 'sync_v3_harness.dart';

void main() {
  test('a late edit loads only its own journal segment and required metadata', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-causal-history-');
    final crypto = CryptoServiceImpl();
    try {
      final keys = await crypto.deriveIdentityKeyPair(List.filled(32, 19));
      final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
      final stream = alice.streamId;
      final engine = SyncV3MergeEngine();
      final live = MergeState();
      final created = alice.build((c) {
        c.create('page-1', 'page');
        c.create('b1', 'paragraph', parent: 'page-1', content: ChangeList.text('v1'));
      });
      final edit2 = alice.build((c) => c.field('b1', 'content', base: [ValueVersionId(created.txId, 1)], value: ChangeList.text('v2')));
      final edit3 = alice.build((c) => c.field('b1', 'content', base: [ValueVersionId(edit2.txId, 0)], value: ChangeList.text('v3')));
      for (final tx in [created, edit2, edit3]) {
        expect(engine.apply(live, tx).status, ApplyStatus.applied);
      }

      final syncRoot = p.join(temp.path, '.sync');
      final writer = SegmentOwnerWriter(streamId: stream, segmentId: 'seg-0001', privateKeyBase64Url: keys.privateKeyBase64Url, crypto: crypto);
      var bytes = <int>[];
      for (final tx in [created, edit2, edit3]) {
        bytes = await writer.append(tx);
      }
      final file = File(p.join(syncRoot, syncStreamsDirName, stream.canonical, 'seg-0001.active.jsonl'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);

      final restored = const MergeStateCodec().decode(const MergeStateCodec().encode(live));
      final history = JournalCausalHistory(syncRoot: syncRoot, ownStreamId: stream, ownPublicKey: keys.publicKeyBase64Url, crypto: crypto);

      final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');
      final lateBranch = bob.build(
        (c) => c.field('b1', 'content', base: [ValueVersionId(created.txId, 1)], value: ChangeList.text('late-branch')),
        alsoParents: [created.txId],
      );
      for (var attempt = 0; attempt < 8; attempt++) {
        final result = engine.apply(restored, lateBranch);
        if (result.status != ApplyStatus.pending) {
          expect(result.status, ApplyStatus.applied);
          break;
        }
        await history.ensure(restored, result);
        if (attempt == 7) fail('causal hydration did not finish');
      }

      expect(history.segmentsRead, 1, reason: 'all required records came from the one matching signed segment');
      expect(restored.transactions.length, 2, reason: 'only the created parent and the late branch are needed');
      expect(restored.block('b1').content.headKeys, hasLength(2), reason: 'the late branch becomes a conflict, not a replayed history');
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });
}
