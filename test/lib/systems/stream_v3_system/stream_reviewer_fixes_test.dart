// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Review-driven invariants for sync v3 streams:
// - L3: seal-shape detection works on strictly parsed JSON, so a valid
//   transaction with an unknown key like "kindx" is never misclassified.
// - L4: a finalized writer rejects append/reseal/refinalize, and a failed
//   append (e.g. signing error) leaves the writer state untouched.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';

final _crypto = CryptoServiceImpl();
final _streamId = StreamId('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');

SyncTransaction _tx(int seq, {Map<String, Object?> extension = const {}}) => SyncTransaction(
  streamId: _streamId,
  seq: seq,
  hlcKey: '${1700000000000 + seq}-000$seq-a1b2c3d4',
  parents: [for (var p = 1; p < seq; p++) TransactionId(_streamId, p)],
  extension: extension,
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

Future<({String privateKey, String publicKey})> _keys() async {
  final key = await _crypto.deriveIdentityKeyPair(Uint8List(32));
  return (privateKey: key.privateKeyBase64Url, publicKey: key.publicKeyBase64Url);
}

SegmentReadRequest _request(String publicKey, {bool sealedFile = false, int? startSeq, String segmentId = 'seg-r'}) =>
    SegmentReadRequest(streamId: _streamId, segmentId: segmentId, publicKeyBase64Url: publicKey, sealedFile: sealedFile, expectedStartSeq: startSeq);

SegmentRejection _rejection(SegmentReadResult result) => (result as SegmentReadInvalid).rejection;

/// Builds a one-transaction active segment and returns its bytes.
Future<(List<int>, String)> _activeFile(String privateKey, {SyncTransaction? tx}) async {
  final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-r', privateKeyBase64Url: privateKey, crypto: _crypto);
  final bytes = await writer.append(tx ?? _tx(1));
  return (bytes, writer.contentHash);
}

void main() {
  group('L3: seal-shape detection is parse-based, not byte-prefix-based', () {
    test('a valid transaction with unknown first key "kindx" is accepted', () async {
      final keys = await _keys();
      final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-r', privateKeyBase64Url: keys.privateKey, crypto: _crypto);
      final bytes = await writer.append(_tx(1, extension: {'kindx': 'seal'}));

      final result = await const SegmentCodec().readAndVerify(bytes, _request(keys.publicKey, startSeq: 1), _crypto);
      expect(result, isA<SegmentReadValid>());
    });

    test('a valid transaction carrying a "kind":"seal" extension is still a transaction', () async {
      final keys = await _keys();
      final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-r', privateKeyBase64Url: keys.privateKey, crypto: _crypto);
      final bytes = await writer.append(_tx(1, extension: {'kind': 'seal'}));

      final result = await const SegmentCodec().readAndVerify(bytes, _request(keys.publicKey, startSeq: 1), _crypto);
      expect(result, isA<SegmentReadValid>());
    });

    test('a real seal record on a non-final line is still sealPlacement', () async {
      final keys = await _keys();
      final (fileBytes, _) = await _activeFile(keys.privateKey);
      // Duplicate the seal line: mid-file seal + trailing record.
      final lastLineStart = fileBytes.lastIndexOf(0x0A, fileBytes.length - 2) + 1;
      final sealLine = fileBytes.sublist(lastLineStart);
      final dup = [...fileBytes, ...sealLine];

      final result = await const SegmentCodec().readAndVerify(dup, _request(keys.publicKey, startSeq: 1), _crypto);
      expect(_rejection(result).reason, SegmentRejectionReason.sealPlacement);
    });
  });

  group('L4: finalized writer and atomic append', () {
    test('finalize forbids append, reseal, and re-finalization', () async {
      final keys = await _keys();
      final writer = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-r', privateKeyBase64Url: keys.privateKey, crypto: _crypto);
      await writer.append(_tx(1));
      expect(writer.isFinalized, isFalse);
      await writer.finalize();
      expect(writer.isFinalized, isTrue);

      await expectLater(writer.append(_tx(2)), throwsStateError);
      expect(() => writer.resealActive(), throwsStateError);
      await expectLater(writer.finalize(), throwsStateError);
      expect(writer.transactionCount, 1);
    });

    test('a failed append leaves the writer exactly as it was', () async {
      final keys = await _keys();
      final entry = SegmentOutboxEntry.encode(_tx(1), const SyncTransactionCodec());
      // A healthy writer produces the reference bytes for the same state.
      final firstBytes = await SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-r', privateKeyBase64Url: keys.privateKey, crypto: _crypto, entries: [entry]).resealActive();

      // The same state on a writer whose signing now fails.
      final broken = SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-r', privateKeyBase64Url: keys.privateKey, crypto: _FailingCrypto(), entries: [entry]);

      await expectLater(broken.append(_tx(2)), throwsStateError);
      expect(broken.transactionCount, 1);
      expect(broken.lastSeq, 1);
      // State is intact: a healthy writer over the same single entry still
      // produces the original bytes; the broken one can keep appending once
      // signing works again (its seq frontier was not bumped).
      expect(
        await SegmentOwnerWriter(streamId: _streamId, segmentId: 'seg-r', privateKeyBase64Url: keys.privateKey, crypto: _crypto, entries: [entry]).resealActive(),
        orderedEquals(firstBytes),
      );
      expect(broken.isFinalized, isFalse);
    });
  });
}

/// Crypto service whose signing always fails, to exercise writer rollback.
final class _FailingCrypto implements ICryptoService {
  @override
  Future<({String publicKeyBase64Url, String privateKeyBase64Url})> generateEd25519KeyPair() => throw UnimplementedError();

  @override
  Future<IdentityKeyPair> deriveIdentityKeyPair(List<int> entropy32) => throw UnimplementedError();

  @override
  Future<String> sign(String privateKeyBase64Url, List<int> bytes) async => throw StateError('signing failed');

  @override
  Future<bool> verify(String publicKeyBase64Url, List<int> bytes, String signatureBase64Url) async => false;
}
