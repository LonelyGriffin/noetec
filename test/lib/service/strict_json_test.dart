// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/strict_json.dart';

void main() {
  group('parseStrictJson —', () {
    test('parses a noncanonical document, preserving member order', () {
      final value = parseStrictJson(utf8.encode('{\n  "b": 1, "a": [ true, null, "x" ]\n}'));
      expect(value, isA<Map<String, Object?>>());
      expect((value! as Map<String, Object?>).keys.toList(), ['b', 'a']);
    });

    test('rejects duplicate keys at any depth', () {
      expect(() => parseStrictJson(utf8.encode('{"a":1,"a":2}')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode('{"outer":{"x":1,"x":2}}')), throwsA(isA<FormatException>()));
    });

    test('rejects floating-point numbers, accepts boundary-safe integers', () {
      expect(() => parseStrictJson(utf8.encode('1.5')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode('1e3')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode('{"a":-0.25}')), throwsA(isA<FormatException>()));
      expect(parseStrictJson(utf8.encode('9007199254740991')), 9007199254740991);
      expect(parseStrictJson(utf8.encode('-9007199254740991')), -9007199254740991);
      expect(() => parseStrictJson(utf8.encode('9007199254740992')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode('-9007199254740992')), throwsA(isA<FormatException>()));
    });

    test('rejects invalid UTF-8', () {
      expect(() => parseStrictJson([0x22, 0xC3, 0x28, 0x22]), throwsA(isA<FormatException>()));
    });

    test('rejects trailing content and leading zeros', () {
      expect(() => parseStrictJson(utf8.encode('{"a":1} {"b":2}')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode('{"a":01}')), throwsA(isA<FormatException>()));
    });

    test('handles string escapes and rejects lone surrogates', () {
      expect(parseStrictJson(utf8.encode(r'"a\nb\u0021"')), 'a\nb!');
      expect(parseStrictJson(utf8.encode(r'"\uD83C\uDF89"')), '🎉');
      expect(() => parseStrictJson(utf8.encode(r'"\uD83C"')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode(r'"\uDF89"')), throwsA(isA<FormatException>()));
    });

    test('rejects raw control characters inside strings', () {
      expect(() => parseStrictJson(utf8.encode('"a\nb"')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode('"a\tb"')), throwsA(isA<FormatException>()));
      expect(() => parseStrictJson(utf8.encode('"a\u0001b"')), throwsA(isA<FormatException>()));
    });
  });

  group('writeStrictJson —', () {
    test('sorts plain map keys by escaped bytes and keeps list order', () {
      expect(
        utf8.decode(
          writeStrictJson({
            'b': [2, 1],
            'a"': true,
            'a': null,
          }),
        ),
        '{"a":null,"a\\"":true,"b":[2,1]}',
      );
    });

    test('OrderedJsonObject emits members in the given order', () {
      final value = OrderedJsonObject.of({'zeta': 1, 'alpha': 2, 'id': 3}, firstKeys: ['id']);
      expect(utf8.decode(writeStrictJson(value)), '{"id":3,"alpha":2,"zeta":1}');
    });

    test('uses the stable escaping profile: short escapes and fixed \\u00xx for other C0 controls', () {
      expect(utf8.decode(writeStrictJson('a"b\\c')), '"a\\"b\\\\c"');
      expect(utf8.decode(writeStrictJson('a\nb\rc\td\be\ff')), '"a\\nb\\rc\\td\\be\\ff"');
      expect(utf8.decode(writeStrictJson('a\u000bb')), '"a\\u000bb"');
      expect(utf8.decode(writeStrictJson('привет')), '"привет"');
    });

    test('output is valid per dart:convert jsonDecode and round-trips', () {
      final tricky = ['a\nb', 'q"u\\ote', '\u0001\u001f', 'emoji 🎉', 'tab\there'];
      for (final value in tricky) {
        expect(jsonDecode(utf8.decode(writeStrictJson(value))), value);
      }
      final document = <String, Object?>{'nested': tricky, 'n': -42};
      expect(jsonDecode(utf8.decode(writeStrictJson(document))), document);
    });

    test('rejects unpaired surrogates in programmatically built strings and keys', () {
      expect(() => writeStrictJson('a\uD83Cb'), throwsA(isA<ArgumentError>()));
      expect(() => writeStrictJson('a\uDF89'), throwsA(isA<ArgumentError>()));
      expect(() => writeStrictJson(<String, Object?>{'\uD83C': 1}), throwsA(isA<ArgumentError>()));
      // Valid pairs and Unicode pass through unnormalized.
      expect(utf8.decode(writeStrictJson('\uD83C\uDF89 e\u0301')), '"🎉 é"');
    });

    test('rejects doubles and out-of-range integers', () {
      expect(() => writeStrictJson(1.0), throwsA(isA<ArgumentError>()));
      expect(() => writeStrictJson({'a': 9007199254740992}), throwsA(isA<ArgumentError>()));
    });

    test('read/write round trip is byte-stable for a shuffled map', () {
      final first = <String, Object?>{
        'k10': 1,
        'k2': [3, 'x'],
        'k1': {'n': null},
      };
      final reversed = <String, Object?>{
        'k1': {'n': null},
        'k2': [3, 'x'],
        'k10': 1,
      };
      final firstBytes = writeStrictJson(first);
      expect(writeStrictJson(reversed), firstBytes);
      expect(writeStrictJson(parseStrictJson(firstBytes)), firstBytes);
    });
  });
}
