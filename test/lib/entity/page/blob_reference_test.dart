// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Typed blob references in the shared block/inline schema
// (openspec/reference/content-addressed-blobs-v1.md §1, §3, §7): identity is
// (algorithm, hash) only, metadata is never identity, unknown members survive a
// read/write cycle, malformed references are rejected rather than guessed, and media
// keeps its `blob` type instead of degrading to plain text.

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';

String sha256HexOf(List<int> bytes) => sha256.convert(bytes).toString();

BlobReference referenceFor(List<int> bytes, {String? mime, String? name}) =>
    BlobReference(algorithm: 'sha256', hash: sha256HexOf(bytes), size: bytes.length, mime: mime, name: name);

void main() {
  group('BlobReference identity and known SHA-256 vectors', () {
    test('known vectors: empty and "abc"', () {
      const emptyHash = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
      const abcHash = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

      expect(sha256HexOf(const []), emptyHash);
      expect(sha256HexOf('abc'.codeUnits), abcHash);

      final empty = BlobReference(algorithm: 'sha256', hash: emptyHash, size: 0);
      final abc = BlobReference(algorithm: 'sha256', hash: abcHash, size: 3, mime: 'text/plain', name: 'abc.txt');
      expect(empty.identityKey, 'sha256:$emptyHash');
      expect(abc.identityKey, 'sha256:$abcHash');
      expect(empty.size, 0);
    });

    test('metadata is not identity: same hash with different name/mime compares equal', () {
      final a = referenceFor([1, 2, 3], mime: 'image/png', name: 'a.png');
      final b = referenceFor([1, 2, 3], mime: 'application/octet-stream', name: 'b.png');
      final c = referenceFor([1, 2, 4]);
      expect(a, b);
      expect(a, isNot(c));
      expect(a.hashCode, b.hashCode);
    });
  });

  group('strict validation', () {
    final validHash = sha256HexOf([9, 9, 9]);

    test('rejects malformed hashes, alternate algorithms, unsafe sizes, and type-confused members', () {
      expect(() => BlobReference(algorithm: 'sha256', hash: validHash.toUpperCase(), size: 3), throwsArgumentError);
      expect(() => BlobReference(algorithm: 'sha256', hash: validHash.substring(0, 63), size: 3), throwsArgumentError);
      expect(() => BlobReference(algorithm: 'sha256', hash: '${validHash.substring(0, 63)}g', size: 3), throwsArgumentError);
      expect(() => BlobReference(algorithm: 'sha256', hash: 'a/a${validHash.substring(3)}', size: 3), throwsArgumentError);
      expect(() => BlobReference(algorithm: 'sha512', hash: validHash, size: 3), throwsArgumentError);
      expect(() => BlobReference(algorithm: 'sha256', hash: validHash, size: -1), throwsArgumentError);
      expect(() => BlobReference.fromJson({'algorithm': 'sha256', 'hash': validHash, 'size': '3'}), throwsArgumentError);
      expect(() => BlobReference.fromJson({'algorithm': 'sha256', 'hash': validHash, 'size': 3, 'mime': 7}), throwsArgumentError);
      expect(() => BlobReference.fromJson({'algorithm': 'sha256', 'hash': validHash, 'size': 3, 'name': false}), throwsArgumentError);
    });

    test('rejects unknown members reusing known keys', () {
      expect(() => BlobReference(algorithm: 'sha256', hash: validHash, size: 3, unknownMembers: {'size': 4}), throwsArgumentError);
    });
  });

  group('JSON roundtrip', () {
    test('fromJson/toJson preserves unknown members and member presence', () {
      final json = <String, Object?>{
        'algorithm': 'sha256',
        'hash': sha256HexOf([5]),
        'size': 1,
        'mime': 'image/png',
        'name': 'diagram.png',
        'preview': {'w': 100},
        'tag': 'x',
      };
      final reference = BlobReference.fromJson(json);
      expect(reference.unknownMembers, {
        'preview': {'w': 100},
        'tag': 'x',
      });
      final encoded = reference.toJson();
      expect(encoded['algorithm'], 'sha256');
      expect(encoded['hash'], json['hash']);
      expect(encoded['size'], 1);
      expect(encoded['mime'], 'image/png');
      expect(encoded['name'], 'diagram.png');
      expect(encoded['preview'], {'w': 100});
      expect(encoded['tag'], 'x');

      // mime/name absence stays absence through a cycle.
      final bare = BlobReference.fromJson({'algorithm': 'sha256', 'hash': json['hash'], 'size': 1});
      expect(bare.toJson().containsKey('mime'), isFalse);
      expect(bare.toJson().containsKey('name'), isFalse);
    });
  });

  group('inline codec integration', () {
    test('InlineValue.blob keeps the blob type and carries the reference fields', () {
      final reference = referenceFor([1, 2, 3], mime: 'image/png', name: 'diagram.png');
      final inline = InlineValue.blob(reference, extra: {'caption': 'fig 1'});
      expect(inline.type, 'blob');
      expect(inline.fields['algorithm'], 'sha256');
      expect(inline.fields['hash'], reference.hash);
      expect(inline.fields['size'], 3);
      expect(inline.fields['mime'], 'image/png');
      expect(inline.fields['name'], 'diagram.png');
      expect(inline.fields['caption'], 'fig 1');
    });

    test('InlineValue.blob refuses extra members that would override the typed reference', () {
      final reference = referenceFor([1, 2, 3]);
      expect(() => InlineValue.blob(reference, extra: {'hash': 'a' * 64}), throwsArgumentError);
      expect(() => InlineValue.blob(reference, extra: {'size': 999}), throwsArgumentError);
      expect(() => InlineValue.blob(reference, extra: {'mime': 'text/plain', 'name': 'x.png'}), throwsArgumentError);
      // Unknown members remain allowed and preserved.
      final inline = InlineValue.blob(
        reference,
        extra: {
          'caption': 'ok',
          'unknown': const {'nested': true},
        },
      );
      expect(inline.fields['caption'], 'ok');
      expect(inline.fields['unknown'], {'nested': true});
      expect(inline.fields['hash'], reference.hash);
    });
  });
}
