// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/canonical_json.dart' as cj;

/// `canonicalJson` is the thin sync-facing facade over the shared strict JSON
/// primitives (service/strict_json.dart); page v4 projections and sync
/// signing inputs therefore use one escaping profile, one key ordering, and
/// one number model. Old v2 wire bytes are intentionally not pinned.
void main() {
  String encode(Object? value) => utf8.decode(cj.canonicalJson.encode(value));

  group('canonicalJson.encode —', () {
    test('is deterministic: member order of the input map does not matter', () {
      final first = <String, Object?>{'zeta': 1, 'alpha': 2, 'mid': null};
      final reversed = <String, Object?>{'mid': null, 'alpha': 2, 'zeta': 1};
      expect(encode(reversed), encode(first));
      expect(encode(first), '{"alpha":2,"mid":null,"zeta":1}');
    });

    test('shares the strict escaping profile and does not normalize Unicode', () {
      expect(encode('a\nb"q\\'), '"a\\nb\\"q\\\\"');
      expect(encode('\u0001'), '"\\u0001"');
      expect(encode('e\u0301'), '"e\u0301"');
      expect(encode('привет'), '"привет"');
    });

    test('numbers are safe integers only, at every depth', () {
      expect(encode(-42), '-42');
      expect(encode(9007199254740991), '9007199254740991');
      expect(() => cj.canonicalJson.encode(1.5), throwsA(isA<ArgumentError>()));
      expect(() => cj.canonicalJson.encode(1.0), throwsA(isA<ArgumentError>()));
      expect(() => cj.canonicalJson.encode(<String, Object?>{'a': 2.0}), throwsA(isA<ArgumentError>()));
      expect(() => cj.canonicalJson.encode(<Object?>[9007199254740992]), throwsA(isA<ArgumentError>()));
    });

    test('rejects unpaired surrogates instead of replacing them', () {
      expect(() => cj.canonicalJson.encode('a\uD83Cb'), throwsA(isA<ArgumentError>()));
    });
  });

  group('canonicalJson.decode —', () {
    test('round-trips encode output byte for byte', () {
      final bytes = cj.canonicalJson.encode({
        'b': [2, 1],
        'a': {'nested': 'x'},
      });
      final decoded = cj.canonicalJson.decode(bytes);
      expect(decoded, {
        'a': {'nested': 'x'},
        'b': [2, 1],
      });
      expect(cj.canonicalJson.encode(decoded), bytes);
    });

    test('accepts noncanonical whitespace but rejects duplicate keys', () {
      expect(cj.canonicalJson.decode(utf8.encode('{ "a" : 1 }')), {'a': 1});
      expect(() => cj.canonicalJson.decode(utf8.encode('{"a":1,"a":2}')), throwsA(isA<FormatException>()));
    });

    test('rejects invalid UTF-8, floats, and trailing content', () {
      expect(() => cj.canonicalJson.decode([0x22, 0xC3, 0x28, 0x22]), throwsA(isA<FormatException>()));
      expect(() => cj.canonicalJson.decode(utf8.encode('1e3')), throwsA(isA<FormatException>()));
      expect(() => cj.canonicalJson.decode(utf8.encode('{"a":1} {"b":2}')), throwsA(isA<FormatException>()));
    });
  });
}
