// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The outbox adapter (segment_outbox_adapter.dart): WriterStateStore
// recovery rows (exact txBytes without LF + affected set) become
// SegmentOutboxEntry values that rebuild the exact covered prefix after a
// torn write (§9.1), and a writer reconstructed from them reproduces the
// originally published bytes.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_outbox_adapter.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';

final _crypto = CryptoServiceImpl();
final _streamId = StreamId('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');

SyncTransaction _tx(int seq) => SyncTransaction(
  streamId: _streamId,
  seq: seq,
  hlcKey: '${1700000000000 + seq}-000$seq-a1b2c3d4',
  parents: [for (var p = 1; p < seq; p++) TransactionId(_streamId, p)],
  changes: [
    CreateBlockChange(
      blockId: 'block-$seq',
      type: 'paragraph',
      parentId: null,
      orderKey: 'a',
      content: [
        {'type': 'text', 'text': 'tx $seq'},
      ],
    ),
  ],
);

void main() {
  test('adapter decodes the transaction, appends LF, and keeps the affected set apart', () async {
    const codec = SyncTransactionCodec();
    final tx = _tx(1);
    final txBytes = Uint8List.fromList(codec.encode(tx));

    final entry = segmentOutboxEntryFromActive(ActiveSegmentEntry(seq: 1, txBytes: txBytes, affectedBlockIds: ['block-1']));

    expect(entry.transaction.txId, tx.txId);
    expect(entry.lineBytes, orderedEquals([...txBytes, 0x0A]));
  });

  test('writer reconstructed from recovery rows reproduces the published bytes', () async {
    const codec = SyncTransactionCodec();
    final key = await _crypto.deriveIdentityKeyPair(Uint8List(32));

    final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-adapt', privateKeyBase64Url: key.privateKeyBase64Url, crypto: _crypto);
    await writer.append(_tx(1));
    final published = await writer.append(_tx(2));

    // Recovery: the store hands back exact bytes WITHOUT the LF terminator.
    final recoveryRows = <ActiveSegmentEntry>[
      for (final tx in [_tx(1), _tx(2)]) ActiveSegmentEntry(seq: tx.seq, txBytes: Uint8List.fromList(codec.encode(tx)), affectedBlockIds: ['block-${tx.seq}']),
    ];

    final rebuilt = SegmentOwnerWriter.reconstruct(
      streamId: _streamId,
      segmentId: 'seg-adapt',
      privateKeyBase64Url: key.privateKeyBase64Url,
      crypto: _crypto,
      outbox: segmentOutboxEntriesFromActive(recoveryRows),
    );
    expect(await rebuilt.resealActive(), orderedEquals(published));
  });

  test('corrupted recovery data is rejected loudly, not silently resealed', () {
    const codec = SyncTransactionCodec();
    final good = codec.encode(_tx(1));

    // Seq mismatch between row and decoded transaction.
    expect(() => segmentOutboxEntryFromActive(ActiveSegmentEntry(seq: 99, txBytes: Uint8List.fromList(good), affectedBlockIds: const [])), throwsArgumentError);
    // LF terminator included in the stored bytes (would double the newline).
    expect(() => segmentOutboxEntryFromActive(ActiveSegmentEntry(seq: 1, txBytes: Uint8List.fromList([...good, 0x0A]), affectedBlockIds: const [])), throwsArgumentError);
    // Undecodable bytes.
    expect(() => segmentOutboxEntryFromActive(ActiveSegmentEntry(seq: 1, txBytes: Uint8List.fromList(utf8.encode('{bad')), affectedBlockIds: const [])), throwsArgumentError);
  });
}
