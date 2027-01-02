// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Transaction codec conformance (openspec/reference/sync-transactions.md
// §2–§3): strict identities, duplicate change rejection, unknown required
// semantics unsupported, unknown optional members preserved verbatim.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/strict_json.dart';

import 'sync_harness.dart';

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
      'v': 'dev',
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
      'v': 'dev',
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
      'v': 'dev',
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
      'v': 'dev',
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
      'v': 'dev',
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
      'v': 'dev',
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
    final wireDelete = writeStrictJson({
      'format': 'noetec.transaction',
      'v': 'dev',
      'stream': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      'seq': 1,
      'txId': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      'hlc': '1000-0000-a1b2c3d4',
      'parents': <String>[],
      'changes': [
        {'kind': 'delete', 'block': 'b1', 'base': <String>[], 'version': 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1/0'},
      ],
    });
    final decodedDelete = codec.decode(wireDelete);
    expect(decodedDelete.changes.single, isA<DeleteBlocksChange>());
  });

  test('an empty changes array is rejected by the codec without a protocol marker', () {
    final noMarker = writeStrictJson({
      'format': 'noetec.transaction',
      'v': 'dev',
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
      'v': 'dev',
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

  test('malformed identities, txId mismatch, unsupported markers, and wrong value-version positions are rejected', () {
    Map<String, Object?> envelope({
      String? stream = 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001',
      int? seq = 1,
      String? txId = 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#1',
      String? hlc = '1000-0000-a1b2c3d4',
      Object? marker = 'dev',
      List<Object?>? changes,
    }) => {'format': 'noetec.transaction', 'v': marker, 'stream': stream, 'seq': seq, 'txId': txId, 'hlc': hlc, 'parents': <String>[], 'changes': changes ?? <Object?>[]};

    expect(() => codec.decode(writeStrictJson(envelope(stream: 'aaaaaaaa-0000-4000-8000-000000000001'))), throwsA(isA<TransactionFormatException>()));
    expect(
      () => codec.decode(writeStrictJson(envelope(txId: 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001#2'))),
      throwsA(isA<TransactionFormatException>()),
    );
    expect(() => codec.decode(writeStrictJson(envelope(hlc: 'not-an-hlc'))), throwsA(isA<TransactionFormatException>()));
    for (final marker in <Object?>[2, 3, '3', null]) {
      expect(() => codec.decode(writeStrictJson(envelope(marker: marker))), throwsA(isA<TransactionFormatException>()), reason: 'unsupported marker: $marker');
    }
    final numericVersionEnvelope = envelope()
      ..remove('v')
      ..['version'] = 3;
    expect(
      () => codec.decode(writeStrictJson(numericVersionEnvelope)),
      throwsA(isA<TransactionFormatException>()),
      reason: 'the superseded numeric envelope is generically unsupported',
    );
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

  test('canonical encoding is deterministic and uses the exact development marker order', () {
    final tx = sampleTransaction();
    expect(codec.encode(tx), codec.encode(tx));
    expect(tx.toJson().keys.take(8), ['format', 'v', 'stream', 'seq', 'txId', 'hlc', 'parents', 'changes']);
    expect(String.fromCharCodes(codec.encode(tx)), startsWith('{"format":"noetec.transaction","v":"dev","stream":'));
  });

  group('strict null members and canonical scalar forms —', () {
    const stream = 'aaaaaaaa-0000-4000-8000-000000000001--00000000-1111-4000-8000-000000000001';

    Map<String, Object?> createEnvelope(Map<String, Object?> change, {String hlc = '1000-0000-a1b2c3d4', String txId = '$stream#1'}) => {
      'format': 'noetec.transaction',
      'v': 'dev',
      'stream': stream,
      'seq': 1,
      'txId': txId,
      'hlc': hlc,
      'parents': <String>[],
      'changes': [
        {'kind': 'create', 'block': 'b1', 'type': 'paragraph', 'parent': null, 'order': 'n', ...change},
      ],
    };

    test('create with explicit "content": null decodes without TypeError and treats content as absent', () {
      final decoded = codec.decode(writeStrictJson(createEnvelope({'content': null})));
      final create = decoded.changes.single as CreateBlockChange;
      expect(create.content, isNull);
      expect(create.toJson().containsKey('content'), isFalse);
    });

    test('explicit "props": null is rejected instead of silently losing member presence on re-encode', () {
      expect(() => codec.decode(writeStrictJson(createEnvelope({'props': null}))), throwsA(isA<TransactionFormatException>()));
    });

    test('non-canonical TransactionId and ValueVersionId strings (+1, leading zeros, hex, negative) are rejected', () {
      expect(() => TransactionId.parse('$stream#+1'), throwsFormatException);
      expect(() => TransactionId.parse('$stream#01'), throwsFormatException);
      expect(() => TransactionId.parse('$stream#0x10'), throwsFormatException);
      expect(() => TransactionId.parse('$stream# 1'), throwsFormatException);
      expect(() => TransactionId.parse('$stream#-1'), throwsFormatException);
      expect(() => ValueVersionId.parse('$stream#1/+1'), throwsFormatException);
      expect(() => ValueVersionId.parse('$stream#1/00'), throwsFormatException);
      expect(() => ValueVersionId.parse('$stream#1/-0'), throwsFormatException);
      expect(() => ValueVersionId.parse('$stream#1/0x1'), throwsFormatException);

      expect(() => codec.decode(writeStrictJson(createEnvelope(const {}, txId: '$stream#01'))), throwsA(isA<TransactionFormatException>()));
      expect(
        () => codec.decode(
          writeStrictJson({
            ...createEnvelope(const {}),
            'changes': [
              {
                'kind': 'delete',
                'block': 'b1',
                'base': ['$stream#+1/0'],
                'version': '$stream#1/0',
              },
            ],
          }),
        ),
        throwsA(isA<TransactionFormatException>()),
      );
      expect(
        () => codec.decode(
          writeStrictJson({
            ...createEnvelope(const {}),
            'changes': [
              {'kind': 'delete', 'block': 'b1', 'base': <String>[], 'version': '$stream#1/+0'},
            ],
          }),
        ),
        throwsA(isA<TransactionFormatException>()),
      );
      expect(
        () => codec.decode(
          writeStrictJson({
            ...createEnvelope(const {}),
            'parents': ['$stream#01'],
          }),
        ),
        throwsA(isA<TransactionFormatException>()),
      );
    });

    test('non-canonical HLC keys (+1, leading zeros, counter > ffff, negative, uppercase) are rejected', () {
      for (final badHlc in [
        '+1000-0000-a1b2c3d4',
        '01000-0000-a1b2c3d4',
        '-1-0000-a1b2c3d4',
        '1000-+1-a1b2c3d4',
        '1000--1-a1b2c3d4',
        '1000-0x0001-a1b2c3d4',
        '1000-00001-a1b2c3d4',
        '1000-10000-a1b2c3d4',
        '1000-000A-a1b2c3d4',
      ]) {
        expect(() => Hlc.fromKey(badHlc), throwsFormatException, reason: badHlc);
        expect(() => codec.decode(writeStrictJson(createEnvelope(const {}, hlc: badHlc))), throwsA(isA<TransactionFormatException>()), reason: badHlc);
      }
    });

    test('ResolveStructureChange enforces outcome invariants at runtime', () {
      final version = ValueVersionId.parse('$stream#1/0');
      expect(
        () => ResolveStructureChange(blockId: 'b1', base: const [], version: version),
        throwsArgumentError,
        reason: 'neither a placement nor acceptDelete',
      );
      expect(
        () => ResolveStructureChange(blockId: 'b1', base: const [], version: version, parentId: 'p1'),
        throwsArgumentError,
        reason: 'a resolved placement requires an orderKey',
      );
      expect(
        () => ResolveStructureChange(blockId: 'b1', base: const [], version: version, acceptDelete: true, orderKey: 'n'),
        throwsArgumentError,
        reason: 'acceptDelete cannot carry a placement',
      );
      expect(() => ResolveStructureChange(blockId: 'b1', base: const [], version: version, acceptDelete: true, parentId: 'p1'), throwsArgumentError);
      expect(() => ResolveStructureChange(blockId: 'b1', base: const [], version: version, parentId: 'p1', orderKey: 'Bad-Key'), throwsFormatException);
      expect(ResolveStructureChange(blockId: 'b1', base: const [], version: version, parentId: null, orderKey: 'n').acceptDelete, isFalse);
      expect(ResolveStructureChange(blockId: 'b1', base: const [], version: version, acceptDelete: true).acceptDelete, isTrue);
    });
  });
}
