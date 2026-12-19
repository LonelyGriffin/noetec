// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Transaction codec conformance (docs/contracts/sync-transactions-v3.md
// §2–§3): strict identities, duplicate change rejection, unknown required
// semantics unsupported, unknown optional members preserved verbatim.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/strict_json.dart';

import 'sync_v3_harness.dart';

void main() {
  const codec = SyncTransactionCodec();

  SyncTransaction sampleTransaction() {
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    return alice.build((c) {
      c.create('page1', 'page', order: 'n');
      c.create(
        'b1',
        'paragraph',
        parent: 'page1',
        order: 'a',
        props: const {'title': 'hello'},
        content: [
          {'type': 'text', 'text': 'hi'},
        ],
      );
      c.field('b1', 'props.title', base: [c.versionAt(1)], value: 'bye');
    });
  }

  test('encode/decode round trip preserves the domain shape and unknown members', () {
    final tx = SyncTransaction(
      streamId: StreamId('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001'),
      seq: 1,
      hlcKey: '1000-0000-a1b2c3d4',
      changes: [
        CreateBlockChange(
          blockId: 'b1',
          type: 'paragraph',
          orderKey: 'n',
          extension: const {
            'futureChange': [1, 2, 3],
          },
        ),
      ],
      extension: const {
        'futureEnvelope': {'x': 1},
      },
    );

    final decoded = codec.decode(codec.encode(tx));
    expect(writeStrictJsonString(decoded.toJson()), writeStrictJsonString(tx.toJson()));
    expect(decoded.extension['futureEnvelope'], {'x': 1});
    expect((decoded.changes.first as CreateBlockChange).extension['futureChange'], [1, 2, 3]);
  });

  test('identities round trip through their canonical strings', () {
    final stream = StreamId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001');
    expect(stream.userId, 'aaaaaaaa-0000-4000-8000-000000000001');
    expect(stream.deviceId, '00000000-1111-4000-8000-000000000001');
    final txId = TransactionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#42');
    expect(txId.seq, 42);
    expect(txId.streamId, stream);
    final version = ValueVersionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#42/7');
    expect(version.changeIndex, 7);
    expect(version.transactionId, txId);
    expect(() => StreamId.parse('aaaaaaaa-0000-4000-8000-000000000001'), throwsFormatException);
    expect(() => TransactionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#0'), throwsFormatException);
    expect(() => ValueVersionId.parse('aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#42/x'), throwsFormatException);
    expect(() => StreamId('aaaaaaaa-0000-4000-8000-000000000001', 'de#vice'), throwsFormatException);
  });

  test('duplicate changes for the same (block, field) are rejected', () {
    final bytes = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': [
        {
          'kind': 'field',
          'block': 'b1',
          'field': 'props.status',
          'base': <String>[],
          'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/0',
          'value': 'a',
          'policy': 'conflict',
        },
        {
          'kind': 'field',
          'block': 'b1',
          'field': 'props.status',
          'base': <String>[],
          'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/1',
          'value': 'b',
          'policy': 'conflict',
        },
      ],
    });
    expect(() => codec.decode(bytes), throwsA(isA<TransactionFormatException>()));
  });

  test('two placement changes for the same block are rejected', () {
    final bytes = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': [
        {
          'kind': 'placement',
          'block': 'b1',
          'parent': null,
          'order': 'a',
          'base': <String>[],
          'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/0',
        },
        {
          'kind': 'placement',
          'block': 'b1',
          'parent': null,
          'order': 'b',
          'base': <String>[],
          'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/1',
        },
      ],
    });
    expect(() => codec.decode(bytes), throwsA(isA<TransactionFormatException>()));
  });

  test('an unknown required change kind makes the transaction unsupported', () {
    final bytes = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': [
        {'kind': 'teleport', 'block': 'b1'},
      ],
    });
    expect(() => codec.decode(bytes), throwsA(isA<TransactionSupportException>()));
  });

  test('an unknown required policy makes the transaction unsupported', () {
    final bytes = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': [
        {
          'kind': 'field',
          'block': 'b1',
          'field': 'content',
          'base': <String>[],
          'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/0',
          'value': ChangeList.text('a'),
          'policy': 'crdt-merge',
        },
      ],
    });
    expect(() => codec.decode(bytes), throwsA(isA<TransactionSupportException>()));
  });

  test('deleteProperty round trips and content must be typed inline values', () {
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final tx = alice.build((c) {
      c.create('b1', 'paragraph');
      c.deleteProperty('b1', 'status', base: const []);
    });
    final decoded = codec.decode(codec.encode(tx));
    expect(writeStrictJsonString(decoded.toJson()), writeStrictJsonString(tx.toJson()));
    final deletion = decoded.changes[1] as DeletePropertyChange;
    expect(deletion.key, 'status');
    expect(deletion.version, ValueVersionId(tx.txId, 1));

    // Arbitrary strings are not rich-text content; inline values need a type.
    final badContent = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 2,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#2',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': ['aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1'],
      'changes': [
        {
          'kind': 'field',
          'block': 'b1',
          'field': 'content',
          'base': <String>[],
          'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#2/0',
          'value': 'plain string',
          'policy': 'conflict',
        },
      ],
    });
    expect(() => codec.decode(badContent), throwsA(isA<TransactionFormatException>()));
  });

  test('the codec validates order keys and the shared change-set rules', () {
    Map<String, Object?> envelope(List<Object?> changes) => {
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 2,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#2',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': ['aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1'],
      'changes': changes,
    };

    // An order key outside the restricted schema is rejected at the wire
    // boundary (§7).
    final badOrder = envelope([
      {
        'kind': 'placement',
        'block': 'b1',
        'parent': null,
        'order': 'Not-Valid',
        'base': <String>[],
        'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#2/0',
      },
    ]);
    expect(() => codec.decode(writeStrictJson(badOrder)), throwsA(isA<TransactionFormatException>()));

    // Create and delete of the same ID in one transaction is a conflicting
    // lifecycle duplicate on the wire as well.
    final lifecycle = envelope([
      {'kind': 'create', 'block': 'n1', 'type': 'paragraph', 'parent': null, 'order': 'q'},
      {'kind': 'delete', 'block': 'n1', 'base': <String>[], 'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#2/1'},
    ]);
    expect(() => codec.decode(writeStrictJson(lifecycle)), throwsA(isA<TransactionFormatException>()));
  });

  test('delete round trips as one independent change per block: block, base, version only', () {
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('b1', 'paragraph');
      c.create('b2', 'paragraph', parent: 'b1', order: 'n');
    });
    final tx = alice.build((c) {
      c.delete('b1', base: [ValueVersionId(create.txId, 0)]);
      c.delete('b2', base: [ValueVersionId(create.txId, 1)]);
    });
    final decoded = codec.decode(codec.encode(tx));
    expect(writeStrictJsonString(decoded.toJson()), writeStrictJsonString(tx.toJson()));

    final deletes = decoded.changes.whereType<DeleteBlocksChange>().toList();
    expect(deletes, hasLength(2));
    for (final delete in deletes) {
      expect(delete.toJson().keys, unorderedEquals(['kind', 'block', 'base', 'version']), reason: 'a delete change carries no descendants or retired set');
    }

    // A wire delete change needs no "descendants" member to decode.
    final legacy = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': [
        {'kind': 'delete', 'block': 'b1', 'base': <String>[], 'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/0'},
      ],
    });
    final legacyDecoded = codec.decode(legacy);
    expect(legacyDecoded.changes.single, isA<DeleteBlocksChange>());
  });

  test('an empty changes array is rejected by the codec without a protocol marker', () {
    final noMarker = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': <Object?>[],
    });
    expect(() => codec.decode(noMarker), throwsA(isA<TransactionFormatException>()));

    final marked = writeStrictJson({
      'format': 'noetec.transaction',
      'version': 3,
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': <Object?>[],
      'protocolMarker': 'noetec.epoch',
    });
    final decoded = codec.decode(marked);
    expect(decoded.changes, isEmpty);
    expect(decoded.extension['protocolMarker'], 'noetec.epoch');
  });

  test('malformed identities, txId mismatch, and wrong version positions are rejected', () {
    Map<String, Object?> envelope({
      String? stream = 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      int? seq = 1,
      String? txId = 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      String? hlc = '1000-0000-a1b2c3d4',
      int? version = 3,
      List<Object?>? changes,
    }) => {'format': 'noetec.transaction', 'version': version, 'stream': stream, 'seq': seq, 'txId': txId, 'hlc': hlc, 'parents': <String>[], 'changes': changes ?? <Object?>[]};

    expect(() => codec.decode(writeStrictJson(envelope(stream: 'aaaaaaaa-0000-4000-8000-000000000001'))), throwsA(isA<TransactionFormatException>()));
    expect(
      () => codec.decode(writeStrictJson(envelope(txId: 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#2'))),
      throwsA(isA<TransactionFormatException>()),
    );
    expect(() => codec.decode(writeStrictJson(envelope(hlc: 'not-an-hlc'))), throwsA(isA<TransactionFormatException>()));
    expect(() => codec.decode(writeStrictJson(envelope(version: 2))), throwsA(isA<TransactionFormatException>()));
    expect(
      () => codec.decode(
        writeStrictJson(
          envelope(
            changes: [
              {
                'kind': 'field',
                'block': 'b1',
                'field': 'content',
                'base': <String>[],
                'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/3',
                'value': 'a',
                'policy': 'conflict',
              },
            ],
          ),
        ),
      ),
      throwsA(isA<TransactionFormatException>()),
      reason: 'the version change index must match the change position',
    );
  });

  test('canonical encoding is deterministic', () {
    final tx = sampleTransaction();
    expect(codec.encode(tx), codec.encode(tx));
  });
}
