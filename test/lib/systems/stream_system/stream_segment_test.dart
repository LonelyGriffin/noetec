// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Critical-path tests for sync segments and end seals
// (openspec/reference/sync-transactions.md §8–§9): exact-byte seal vectors,
// append logically replacing the active seal, deterministic reseal,
// finalization WITHOUT a re-sign (identical bytes and signature), torn
// writes, exact-byte signing sensitivity (any prefix/Unicode change
// invalidates the signature), and every structural rejection reason.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/stream_system/segment_codec.dart';
import 'package:noetec/systems/stream_system/segment_owner_writer.dart';
import 'package:noetec/systems/stream_system/segment_seal_codec.dart';

final _crypto = CryptoServiceImpl();

const _publicKey = '6gFpIztD1kAyaKZkmlUhZ1NsAZgcGFgnIltoYEbi1aA';

final _streamId = StreamId('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');

const _goldenFile = '''
{"format":"noetec.transaction","v":"dev","stream":"11111111-2222-3333-4444-555555555555--aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","seq":1,"txId":"11111111-2222-3333-4444-555555555555--aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee#1","hlc":"1700000000001-0001-a1b2c3d4","parents":[],"changes":[{"block":"block-01","content":[{"text":"hello 1","type":"text"}],"kind":"create","order":"a","parent":null,"type":"paragraph"}]}
{"format":"noetec.transaction","v":"dev","stream":"11111111-2222-3333-4444-555555555555--aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","seq":2,"txId":"11111111-2222-3333-4444-555555555555--aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee#2","hlc":"1700000000002-0002-a1b2c3d4","parents":["11111111-2222-3333-4444-555555555555--aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee#1"],"changes":[{"block":"block-02","content":[{"text":"hello 2","type":"text"}],"kind":"create","order":"b","parent":null,"type":"paragraph"}]}
{"kind":"seal","format":"noetec.segment-seal","v":"dev","signature":"dkIq72UCWDTPg17hw0RY-aP_fL8LAN7rGx4BGOMuk9XuFV7GkjYclmGEigP8jcOq5xnSptsdfbt-nxvGDyysBQ"}
''';

SyncTransaction _tx(int seq) => SyncTransaction(
  streamId: _streamId,
  seq: seq,
  hlcKey: '${1700000000000 + seq}-000$seq-a1b2c3d4',
  parents: [for (var p = 1; p < seq; p++) TransactionId(_streamId, p)],
  changes: [
    CreateBlockChange(
      blockId: 'block-0$seq',
      type: 'paragraph',
      parentId: null,
      orderKey: String.fromCharCode(96 + seq),
      content: [
        {'type': 'text', 'text': 'hello $seq'},
      ],
    ),
  ],
);

Future<({String privateKey, SegmentOwnerWriter writer})> _writer({String segmentId = 'seg-0001'}) async {
  final key = await _crypto.deriveIdentityKeyPair(Uint8List(32));
  final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: segmentId, privateKeyBase64Url: key.privateKeyBase64Url, crypto: _crypto);
  return (privateKey: key.privateKeyBase64Url, writer: writer);
}

SegmentReadRequest _request({bool sealedFile = false, int? startSeq, String segmentId = 'seg-0001'}) =>
    SegmentReadRequest(streamId: _streamId, segmentId: segmentId, publicKeyBase64Url: _publicKey, sealedFile: sealedFile, expectedStartSeq: startSeq);

SegmentRejection _rejection(SegmentReadResult result) => (result as SegmentReadInvalid).rejection;

Future<VerifiedSegment> _verify(List<int> bytes, SegmentReadRequest request) async {
  final result = await const SegmentCodec().readAndVerify(bytes, request, _crypto);
  expect(result, isA<SegmentReadValid>(), reason: result is SegmentReadInvalid ? result.rejection.toString() : null);
  return (result as SegmentReadValid).segment;
}

void main() {
  test('the signing input uses the exact unversioned domain and covered bytes', () {
    const prefix = <int>[0, 1, 2, 10, 255];
    expect(segmentContentHashDomain, orderedEquals([...utf8.encode('noetec.segment'), 0x00]));
    expect(const SegmentSealCodec().signingInput(prefix), orderedEquals([...utf8.encode('noetec.segment'), 0x00, ...prefix]));
  });

  test('golden exact-byte seal vector: same logical state yields the same stored bytes', () async {
    final built = await _writer();
    await built.writer.append(_tx(1));
    final bytes = await built.writer.append(_tx(2));

    expect(String.fromCharCodes(bytes), _goldenFile);
    expect(built.writer.coveredBytes, 898);
    expect(built.writer.contentHash, '0734837a0e1441ca86bb112f3a84b0eeb5bc26bf3d2a3994de8d446ebef1eeaf');

    // The stored file verifies end to end; the minimal seal carries no
    // duplicated identity fields — everything is computed from the
    // verified bytes and the file name context.
    final segment = await _verify(bytes, _request(startSeq: 1));
    expect(segment.transactions.map((t) => t.seq), [1, 2]);
    expect(segment.lastSeq, 2);
    expect(segment.segmentId, 'seg-0001');
    expect(segment.isSealed, isFalse);
    expect(segment.contentHash, '0734837a0e1441ca86bb112f3a84b0eeb5bc26bf3d2a3994de8d446ebef1eeaf');
    expect(const SegmentSealCodec().encodeLine(segment.seal), orderedEquals(bytes.sublist(898, bytes.length - 1)));
  });

  test('seal example: the stored seal is exactly kind/format/v/signature', () async {
    final built = await _writer();
    final bytes = await built.writer.append(_tx(1));
    final lines = utf8.decode(bytes).trimRight().split('\n');
    final sealLine = lines.last;
    expect(sealLine, startsWith('{"kind":"seal","format":"noetec.segment-seal","v":"dev","signature":"'));
    expect(sealLine, endsWith('"}'));
    // Strict shape: exactly the four envelope members, nothing else.
    final seal = const SegmentSealCodec().decodeLine(utf8.encode(sealLine));
    expect(seal.toJson().keys, ['kind', 'format', 'v', 'signature']);
  });

  test('append logically replaces the old seal: exactly one end seal, growing covered prefix', () async {
    final built = await _writer();
    final afterFirst = await built.writer.append(_tx(1));
    expect(afterFirst.where((b) => b == 0x0A).length, 2); // tx + seal

    final afterSecond = await built.writer.append(_tx(2));
    // Old seal bytes are gone; the new file is prefix + tx2 + fresh seal.
    expect(afterSecond.where((b) => b == 0x0A).length, 3);
    expect(afterSecond.length, greaterThan(afterFirst.length));
    // The tx1 line is byte-identical in both publications.
    final tx1Line = [...const SyncTransactionCodec().encode(_tx(1)), 0x0A];
    expect(afterSecond.sublist(0, tx1Line.length), orderedEquals(tx1Line));
  });

  test('append rejects non-contiguous sequence and foreign-stream transactions', () async {
    final built = await _writer();
    await built.writer.append(_tx(1));
    expect(() => built.writer.append(_tx(3)), throwsArgumentError);

    final foreign = SyncTransaction(
      streamId: StreamId('22222222-2222-3333-4444-555555555555', 'bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee'),
      seq: 2,
      hlcKey: '1700000000002-0002-a1b2c3d4',
      changes: const [],
      extension: const {'protocolMarker': 'test'},
    );
    expect(() => built.writer.append(foreign), throwsArgumentError);
  });

  test('deterministic reseal: same state and key reproduce the stored bytes; reconstruction from outbox matches', () async {
    final built = await _writer();
    await built.writer.append(_tx(1));
    final published = await built.writer.append(_tx(2));

    expect(await built.writer.resealActive(), orderedEquals(published));

    // Torn-write recovery: rebuild from the durable outbox and republish.
    final rebuilt = SegmentOwnerWriter.reconstruct(
      streamId: _streamId,
      segmentId: 'seg-0001',
      privateKeyBase64Url: built.privateKey,
      crypto: _crypto,
      outbox: [SegmentOutboxEntry.encode(_tx(1), const SyncTransactionCodec()), SegmentOutboxEntry.encode(_tx(2), const SyncTransactionCodec())],
    );
    expect(await rebuilt.resealActive(), orderedEquals(published));
  });

  test('finalization: IDENTICAL bytes and signature, not a re-sign and not a fork', () async {
    final built = await _writer();
    await built.writer.append(_tx(1));
    final active = await built.writer.append(_tx(2));
    final sealed = await built.writer.finalize();

    // The sealed file IS the active file: finalization publishes the same
    // exact bytes under the sealed name.
    expect(sealed, orderedEquals(active));
    expect(built.writer.isFinalized, isTrue);

    // Both roles verify against the same bytes; the role travels with the
    // file name, not with any flag inside the seal.
    final activeSegment = await _verify(active, _request(startSeq: 1));
    final sealedSegment = await _verify(sealed, _request(startSeq: 1, sealedFile: true));
    expect(sealedSegment.contentHash, activeSegment.contentHash);
    expect(sealedSegment.isSealed, isTrue);
    expect(activeSegment.isSealed, isFalse);
    expect(sealedSegment.seal.signature, activeSegment.seal.signature);

    // A sealed writer is immutable.
    await expectLater(built.writer.append(_tx(3)), throwsStateError);
  });

  group('exact-byte signing: any change to any covered byte invalidates the seal', () {
    test('a single flipped byte inside covered user content is rejected', () async {
      final built = await _writer();
      final bytes = await built.writer.append(_tx(1));
      // Offsets inside the 'hello 1' text value of the covered prefix.
      final textOffset = utf8.decode(bytes).indexOf('hello 1');
      for (final offset in [textOffset, textOffset + 3]) {
        final mutated = [...bytes];
        mutated[offset] = mutated[offset] == 0x61 ? 0x62 : 0x61;
        final result = await const SegmentCodec().readAndVerify(mutated, _request(startSeq: 1), _crypto);
        expect(result, isA<SegmentReadInvalid>(), reason: 'offset $offset');
        expect(_rejection(result).reason, SegmentRejectionReason.invalidSignature, reason: 'offset $offset');
      }
      // Flipping a byte inside the seal signature line itself is likewise
      // an invalid signature.
      final sigOffset = bytes.length - 5;
      final mutated = [...bytes];
      mutated[sigOffset] = mutated[sigOffset] == 0x61 ? 0x62 : 0x61;
      final result = await const SegmentCodec().readAndVerify(mutated, _request(startSeq: 1), _crypto);
      expect(_rejection(result).reason, SegmentRejectionReason.invalidSignature);
    });

    test('non-NFC vs NFC Unicode content is covered byte-for-byte (no normalization)', () async {
      final key = await _crypto.deriveIdentityKeyPair(Uint8List(32));
      final tx = SyncTransaction(
        streamId: _streamId,
        seq: 1,
        hlcKey: '1700000000001-0001-a1b2c3d4',
        parents: const [],
        changes: [
          CreateBlockChange(
            blockId: 'block-u',
            type: 'paragraph',
            parentId: null,
            orderKey: 'a',
            content: [
              {'type': 'text', 'text': 'Cafe\u0301'}, // combining acute, NON-NFC
            ],
          ),
        ],
      );
      final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-u', privateKeyBase64Url: key.privateKeyBase64Url, crypto: _crypto);
      final bytes = await writer.append(tx);

      // The stored bytes keep the exact non-NFC form…
      expect(utf8.decode(bytes), contains('Cafe\u0301'));
      // …and they verify as stored.
      final ok = await const SegmentCodec().readAndVerify(
        bytes,
        SegmentReadRequest(streamId: _streamId, segmentId: 'seg-u', publicKeyBase64Url: key.publicKeyBase64Url, sealedFile: false, expectedStartSeq: 1),
        _crypto,
      );
      expect(ok, isA<SegmentReadValid>());

      // Re-encoding the same logical transaction in NFC form changes the
      // covered bytes: the ORIGINAL seal must NOT verify over them, proving
      // the signature binds exact bytes and never normalizes Unicode.
      final nfcTx = SyncTransaction(
        streamId: _streamId,
        seq: 1,
        hlcKey: '1700000000001-0001-a1b2c3d4',
        parents: const [],
        changes: [
          CreateBlockChange(
            blockId: 'block-u',
            type: 'paragraph',
            parentId: null,
            orderKey: 'a',
            content: [
              {'type': 'text', 'text': 'Caf\u00e9'}, // precomposed, NFC
            ],
          ),
        ],
      );
      final nfcLine = [...const SyncTransactionCodec().encode(nfcTx), 0x0A];
      final sealLine = bytes.sublist(bytes.indexOf(0x0A) + 1, bytes.length - 1);
      final prefix = bytes.sublist(0, bytes.indexOf(0x0A) + 1);
      expect(nfcLine.length, isNot(prefix.length));
      expect(
        await const SegmentSealCodec().verifyLine(sealLine, nfcLine, key.publicKeyBase64Url, _crypto),
        isFalse,
        reason: 'the seal over the exact non-NFC bytes must not verify over the NFC re-encoding',
      );
    });

    test('the seal is deterministic: same key and prefix, same signature', () async {
      final key = await _crypto.deriveIdentityKeyPair(Uint8List(32));
      final line = [...const SyncTransactionCodec().encode(_tx(1)), 0x0A];
      const codec = SegmentSealCodec();
      final a = await codec.sign(line, key.privateKeyBase64Url, _crypto);
      final b = await codec.sign(line, key.privateKeyBase64Url, _crypto);
      expect(a.signature, b.signature);
      expect(codec.encodeLine(a), orderedEquals(codec.encodeLine(b)));
    });
  });

  group('reader rejections never apply and never repair', () {
    final bytes = utf8.encode(_goldenFile);

    Future<void> expectReason(List<int> mutated, SegmentRejectionReason reason) async {
      final result = await const SegmentCodec().readAndVerify(mutated, _request(startSeq: 1), _crypto);
      expect(result, isA<SegmentReadInvalid>());
      expect(_rejection(result).reason, reason);
    }

    test('torn write: missing final LF and truncated last line', () async {
      await expectReason(bytes.sublist(0, bytes.length - 1), SegmentRejectionReason.lineStructure);
      // Complete lines, but the seal line was cut mid-object.
      final cut = bytes.sublist(0, bytes.length - 80);
      final result = await const SegmentCodec().readAndVerify([...cut, 0x0A], _request(startSeq: 1), _crypto);
      expect(_rejection(result).reason, SegmentRejectionReason.malformedSeal);
    });

    test('blank line and CRLF are structural violations', () async {
      final withBlank = [...bytes.sublist(0, 100), 0x0A, 0x0A, ...bytes.sublist(100)];
      await expectReason(withBlank, SegmentRejectionReason.lineStructure);
      final withCr = [...bytes.sublist(0, 100), 0x0D, 0x0A, ...bytes.sublist(101)];
      await expectReason(withCr, SegmentRejectionReason.lineStructure);
    });

    test('record after the seal is invalid', () async {
      // A *valid* transaction record appended after the seal: all
      // transaction lines parse, but the last line is not the seal and an
      // earlier line is seal-shaped.
      final extra = [...bytes, ...const SyncTransactionCodec().encode(_tx(3)), 0x0A];
      final result = await const SegmentCodec().readAndVerify(extra, _request(startSeq: 1), _crypto);
      expect(_rejection(result).reason, SegmentRejectionReason.sealPlacement);
    });

    test('a corrupted seal signature is rejected', () async {
      String mutate(String Function(String) f) => f(_goldenFile);

      await expectReason(utf8.encode(mutate((s) => s.replaceFirst(RegExp(r'"signature":"....'), '"signature":"9v47'))), SegmentRejectionReason.invalidSignature);
    });

    test('numeric and missing development markers are malformed seals without source mutation', () async {
      final variants = <String>[
        _goldenFile.replaceFirst('"format":"noetec.segment-seal","v":"dev"', '"format":"noetec.segment-seal","v":3'),
        _goldenFile.replaceFirst('"format":"noetec.segment-seal","v":"dev"', '"format":"noetec.segment-seal","v":2'),
        _goldenFile.replaceFirst('"format":"noetec.segment-seal","v":"dev"', '"format":"noetec.segment-seal","version":3'),
      ];
      for (final variant in variants) {
        final foreign = utf8.encode(variant);
        final original = [...foreign];
        final result = await const SegmentCodec().readAndVerify(foreign, _request(startSeq: 1), _crypto);
        expect(_rejection(result).reason, SegmentRejectionReason.malformedSeal, reason: variant.split('\n').last);
        expect(foreign, orderedEquals(original));
      }
    });

    test('key reordering is a non-canonical seal; an extra seal member is a malformed seal', () async {
      final keys = await _crypto.deriveIdentityKeyPair(Uint8List(32));
      final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-m', privateKeyBase64Url: keys.privateKeyBase64Url, crypto: _crypto);
      final fileBytes = await writer.append(_tx(1));
      final lastLineStart = fileBytes.lastIndexOf(0x0A, fileBytes.length - 2) + 1;
      final prefix = fileBytes.sublist(0, lastLineStart);
      final sealLine = fileBytes.sublist(lastLineStart, fileBytes.length - 1);

      // Reordered members (same signature validity over the exact prefix,
      // but not the one canonical stored form the writer produces).
      final parsed = canonicalJson.decode(sealLine) as Map<String, Object?>;
      final reversed = <String, Object?>{};
      for (final entry in parsed.entries.toList().reversed) {
        reversed[entry.key] = entry.value;
      }
      final reordered = [...prefix, ...canonicalJson.encode(OrderedJsonObject.of(reversed, firstKeys: reversed.keys.toList())), 0x0A];
      final r1 = await const SegmentCodec().readAndVerify(reordered, _request(startSeq: 1, segmentId: 'seg-m'), _crypto);
      expect(_rejection(r1).reason, SegmentRejectionReason.nonCanonicalSeal);

      // An extra unknown member violates the strict minimal envelope.
      parsed['x-custom'] = 1;
      final extra = [...prefix, ...canonicalJson.encode(parsed), 0x0A];
      final r2 = await const SegmentCodec().readAndVerify(extra, _request(startSeq: 1, segmentId: 'seg-m'), _crypto);
      expect(_rejection(r2).reason, SegmentRejectionReason.malformedSeal);
    });

    test('malformed transaction line and sequence gap', () async {
      final corruptTx = _goldenFile.replaceFirst('"hlc":"1700000000001', '"hlc":');
      await expectReason(utf8.encode(corruptTx), SegmentRejectionReason.malformedTransaction);

      final broken = _goldenFile.replaceFirst('"seq":2,', '"seq":3,').replaceFirst('#2","hlc', '#3","hlc');
      await expectReason(utf8.encode(broken), SegmentRejectionReason.seqRangeMismatch);
    });

    test('wrong stream and wrong segment role context', () async {
      final other = SegmentReadRequest(
        streamId: StreamId('22222222-2222-3333-4444-555555555555', 'bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee'),
        segmentId: 'seg-0001',
        publicKeyBase64Url: _publicKey,
        sealedFile: false,
        expectedStartSeq: 1,
      );
      final result = await const SegmentCodec().readAndVerify(bytes, other, _crypto);
      expect(_rejection(result).reason, SegmentRejectionReason.wrongStream);
    });

    test('explicit content:null verifies as absent content; malformed content is a typed rejection without escaping Error', () async {
      final keys = await _crypto.deriveIdentityKeyPair(Uint8List(32));
      final request = SegmentReadRequest(streamId: _streamId, segmentId: 'seg-null', publicKeyBase64Url: keys.publicKeyBase64Url, sealedFile: false, expectedStartSeq: 1);

      Future<List<int>> signLine(String line) async {
        final prefix = [...utf8.encode(line), 0x0A];
        final seal = await const SegmentSealCodec().sign(prefix, keys.privateKeyBase64Url, _crypto);
        return [...prefix, ...const SegmentSealCodec().encodeLine(seal), 0x0A];
      }

      final nullContentLine = _goldenFile.replaceFirst('"content":[{"text":"hello 1","type":"text"}]', '"content":null').split('\n').first;
      final validResult = await const SegmentCodec().readAndVerify(await signLine(nullContentLine), request, _crypto);
      expect(validResult, isA<SegmentReadValid>());
      expect(((validResult as SegmentReadValid).segment.transactions.single.changes.single as CreateBlockChange).content, isNull);

      final badContentLine = _goldenFile.replaceFirst('"content":[{"text":"hello 1","type":"text"}]', '"content":42').split('\n').first;
      final invalidResult = await const SegmentCodec().readAndVerify(await signLine(badContentLine), request, _crypto);
      expect(invalidResult, isA<SegmentReadInvalid>());
      expect((invalidResult as SegmentReadInvalid).rejection.reason, SegmentRejectionReason.malformedTransaction);
    });
  });
}
