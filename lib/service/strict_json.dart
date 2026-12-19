// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Strict JSON primitives shared by the page-file-format-v4 projection, the
// canonicalJson sync codec (service/canonical_json.dart), and future sync v3
// payloads (docs/contracts/page-file-format-v4.md §3, STORAGE_REDESIGN_PLAN.md
// §6): one interoperable number model, duplicate-key detection, deterministic
// member ordering, and one stable escaping profile.

import 'dart:convert';

/// Inclusive bound of the exactly interoperable integer range
/// (docs/contracts/page-file-format-v4.md §3.3).
const int maxSafeInteger = 9007199254740991;

/// Inclusive lower bound of the exactly interoperable integer range
/// (docs/contracts/page-file-format-v4.md §3.3).
const int minSafeInteger = -9007199254740991;

/// Thrown when input violates the strict JSON subset: invalid UTF-8,
/// duplicate object keys, unsafe numbers, malformed documents, or trailing
/// content (docs/contracts/page-file-format-v4.md §3.1, §3.3, §6).
class StrictJsonException extends FormatException {
  StrictJsonException(super.message, [super.source, super.offset]);
}

/// Parses [bytes] as one strict JSON value (§3.1).
///
/// The input MUST be valid UTF-8 with exactly one JSON value; trailing
/// whitespace is allowed, trailing non-whitespace content is rejected.
/// Object keys MUST be unique at every depth. Numbers MUST be integers in
/// the exactly interoperable range [minSafeInteger, maxSafeInteger];
/// floating-point values, NaN, and infinities are rejected. Object member
/// order of the source document is preserved in the returned maps so that
/// readers can retain unknown members verbatim.
Object? parseStrictJson(List<int> bytes) {
  final String text;
  try {
    text = utf8.decode(bytes, allowMalformed: false);
  } on FormatException catch (e) {
    throw StrictJsonException('invalid UTF-8 input: ${e.message}');
  }
  return _StrictJsonParser(text).parse();
}

/// Encodes [value] to canonical UTF-8 bytes.
///
/// Plain [Map]s are emitted with members sorted by their escaped UTF-8 key
/// bytes; [OrderedJsonObject] emits members in the exact given order. This is
/// the single deterministic writer used by the page v4 codec (§3.2).
List<int> writeStrictJson(Object? value) => utf8.encode(writeStrictJsonString(value));

/// String form of [writeStrictJson].
String writeStrictJsonString(Object? value) {
  final buffer = StringBuffer();
  _writeJsonValue(value, buffer, original: value);
  return buffer.toString();
}

/// Escapes a JSON string per the project's shared stable escaping profile
/// (§3.2): `"` and `\` are escaped, `\b`/`\f`/`\n`/`\r`/`\t` use their short
/// forms, and every other U+0000–U+001F code unit becomes a fixed lowercase
/// `\u00xx` escape. Everything else — including non-ASCII and valid surrogate
/// pairs — is emitted as raw UTF-8, without Unicode normalization of user
/// content. Unpaired surrogates are rejected instead of being replaced.
String escapeStrictJsonString(String value) {
  final buffer = StringBuffer();
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    switch (unit) {
      case 0x22:
        buffer.write('\\"');
      case 0x5C:
        buffer.write('\\\\');
      case 0x08:
        buffer.write('\\b');
      case 0x09:
        buffer.write('\\t');
      case 0x0A:
        buffer.write('\\n');
      case 0x0C:
        buffer.write('\\f');
      case 0x0D:
        buffer.write('\\r');
      default:
        if (unit < 0x20) {
          buffer.write('\\u00${unit.toRadixString(16).padLeft(2, '0')}');
        } else if (unit >= 0xD800 && unit <= 0xDBFF) {
          // High surrogate: only valid as part of a pair, never normalized
          // or replaced with U+FFFD.
          if (i + 1 >= value.length) {
            throw ArgumentError.value(value, 'value', 'unpaired surrogate in string');
          }
          final next = value.codeUnitAt(i + 1);
          if (next < 0xDC00 || next > 0xDFFF) {
            throw ArgumentError.value(value, 'value', 'unpaired surrogate in string');
          }
          buffer
            ..writeCharCode(unit)
            ..writeCharCode(next);
          i++;
        } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
          throw ArgumentError.value(value, 'value', 'unpaired surrogate in string');
        } else {
          buffer.writeCharCode(unit);
        }
    }
  }
  return buffer.toString();
}

/// Orders [a] and [b] by the UTF-8 bytes of their escaped forms, the same
/// lexicographic rule the canonical JSON codec uses for map keys. Distinct
/// strings always have distinct escaped bytes, so the order is total.
int compareStrictJsonKeys(String a, String b) {
  final left = utf8.encode(escapeStrictJsonString(a));
  final right = utf8.encode(escapeStrictJsonString(b));
  final length = left.length < right.length ? left.length : right.length;
  for (var i = 0; i < length; i++) {
    final comparison = left[i].compareTo(right[i]);
    if (comparison != 0) return comparison;
  }
  return left.length.compareTo(right.length);
}

/// A JSON object whose members are emitted in the exact given order instead
/// of being sorted. Used for envelope and block objects whose known member
/// order is fixed by the page v4 contract (§3.2).
final class OrderedJsonObject {
  OrderedJsonObject(Iterable<MapEntry<String, Object?>> entries) : entries = List.unmodifiable(entries);

  factory OrderedJsonObject.of(Map<String, Object?> map, {required List<String> firstKeys}) {
    final emitted = <String, Object?>{};
    final ordered = <MapEntry<String, Object?>>[];
    for (final key in firstKeys) {
      if (map.containsKey(key)) {
        ordered.add(MapEntry(key, map[key]));
        emitted[key] = null;
      }
    }
    final rest = map.keys.where((key) => !emitted.containsKey(key)).toList()..sort(compareStrictJsonKeys);
    for (final key in rest) {
      ordered.add(MapEntry(key, map[key]));
    }
    return OrderedJsonObject(ordered);
  }

  final List<MapEntry<String, Object?>> entries;
}

void _writeJsonValue(Object? value, StringBuffer buffer, {required Object? original}) {
  if (value == null) {
    buffer.write('null');
    return;
  }
  if (value is bool) {
    buffer.write(value);
    return;
  }
  if (value is String) {
    buffer
      ..write('"')
      ..write(escapeStrictJsonString(value))
      ..write('"');
    return;
  }
  if (value is int) {
    if (value < minSafeInteger || value > maxSafeInteger) {
      throw ArgumentError.value(original, 'value', 'integer outside the interoperable range (§3.3)');
    }
    buffer.write(value);
    return;
  }
  if (value is num) {
    throw ArgumentError.value(original, 'value', 'floating-point values are not allowed (§3.3)');
  }
  if (value is List<Object?>) {
    buffer.write('[');
    for (var i = 0; i < value.length; i++) {
      if (i > 0) buffer.write(',');
      _writeJsonValue(value[i], buffer, original: original);
    }
    buffer.write(']');
    return;
  }
  if (value is OrderedJsonObject) {
    _writeJsonEntries(value.entries, buffer, original: original);
    return;
  }
  if (value is Map<String, Object?>) {
    final keys = value.keys.toList()..sort(compareStrictJsonKeys);
    _writeJsonEntries([for (final key in keys) MapEntry(key, value[key])], buffer, original: original);
    return;
  }
  throw ArgumentError.value(original, 'value', 'unsupported JSON value of type ${value.runtimeType}');
}

void _writeJsonEntries(List<MapEntry<String, Object?>> entries, StringBuffer buffer, {required Object? original}) {
  buffer.write('{');
  for (var i = 0; i < entries.length; i++) {
    if (i > 0) buffer.write(',');
    buffer
      ..write('"')
      ..write(escapeStrictJsonString(entries[i].key))
      ..write('":');
    _writeJsonValue(entries[i].value, buffer, original: original);
  }
  buffer.write('}');
}

class _StrictJsonParser {
  _StrictJsonParser(this._text);

  final String _text;
  int _offset = 0;

  int get _peek => _offset < _text.length ? _text.codeUnitAt(_offset) : -1;

  StrictJsonException _fail(String message) => StrictJsonException(message, _text, _offset);

  void _skipWhitespace() {
    while (_offset < _text.length) {
      final unit = _text.codeUnitAt(_offset);
      if (unit != 0x20 && unit != 0x09 && unit != 0x0A && unit != 0x0D) break;
      _offset++;
    }
  }

  bool _tryConsume(int unit) {
    if (_peek == unit) {
      _offset++;
      return true;
    }
    return false;
  }

  Object? parse() {
    final value = _readValue();
    _skipWhitespace();
    if (_offset != _text.length) {
      throw _fail('trailing content after the JSON value');
    }
    return value;
  }

  Object? _readValue() {
    _skipWhitespace();
    final unit = _peek;
    if (unit == -1) throw _fail('unexpected end of input');
    if (unit == 0x7B) return _readObject();
    if (unit == 0x5B) return _readArray();
    if (unit == 0x22) return _readString();
    if (unit == 0x74) {
      _readLiteral('true');
      return true;
    }
    if (unit == 0x66) {
      _readLiteral('false');
      return false;
    }
    if (unit == 0x6E) {
      _readLiteral('null');
      return null;
    }
    if (unit == 0x2D || (unit >= 0x30 && unit <= 0x39)) return _readNumber();
    throw _fail('unexpected character');
  }

  void _readLiteral(String literal) {
    if (!_text.startsWith(literal, _offset)) {
      throw _fail('invalid literal');
    }
    _offset += literal.length;
  }

  Map<String, Object?> _readObject() {
    final result = <String, Object?>{};
    _offset++; // '{'
    _skipWhitespace();
    if (_tryConsume(0x7D)) return result;
    while (true) {
      _skipWhitespace();
      if (_peek != 0x22) throw _fail('expected a string object key');
      final key = _readString();
      if (result.containsKey(key)) {
        throw _fail('duplicate object key "$key"');
      }
      _skipWhitespace();
      if (!_tryConsume(0x3A)) throw _fail('expected ":" after object key');
      result[key] = _readValue();
      _skipWhitespace();
      if (_tryConsume(0x2C)) continue;
      if (_tryConsume(0x7D)) return result;
      throw _fail('expected "," or "}" in object');
    }
  }

  List<Object?> _readArray() {
    final result = <Object?>[];
    _offset++; // '['
    _skipWhitespace();
    if (_tryConsume(0x5D)) return result;
    while (true) {
      result.add(_readValue());
      _skipWhitespace();
      if (_tryConsume(0x2C)) continue;
      if (_tryConsume(0x5D)) return result;
      throw _fail('expected "," or "]" in array');
    }
  }

  String _readString() {
    _offset++; // opening quote
    final buffer = StringBuffer();
    while (true) {
      if (_offset >= _text.length) throw _fail('unterminated string');
      final unit = _text.codeUnitAt(_offset);
      if (unit == 0x22) {
        _offset++;
        return buffer.toString();
      }
      if (unit == 0x5C) {
        _offset++;
        _readEscape(buffer);
        continue;
      }
      if (unit < 0x20) {
        throw _fail('unescaped control character in string');
      }
      buffer.writeCharCode(unit);
      _offset++;
    }
  }

  void _readEscape(StringBuffer buffer) {
    if (_offset >= _text.length) throw _fail('unterminated escape sequence');
    final unit = _text.codeUnitAt(_offset);
    switch (unit) {
      case 0x22:
        buffer.writeCharCode(0x22);
        _offset++;
      case 0x5C:
        buffer.writeCharCode(0x5C);
        _offset++;
      case 0x2F:
        buffer.writeCharCode(0x2F);
        _offset++;
      case 0x62:
        buffer.writeCharCode(0x08);
        _offset++;
      case 0x66:
        buffer.writeCharCode(0x0C);
        _offset++;
      case 0x6E:
        buffer.writeCharCode(0x0A);
        _offset++;
      case 0x72:
        buffer.writeCharCode(0x0D);
        _offset++;
      case 0x74:
        buffer.writeCharCode(0x09);
        _offset++;
      case 0x75:
        _offset++;
        _readUnicodeEscape(buffer);
      default:
        throw _fail('invalid escape sequence');
    }
  }

  void _readUnicodeEscape(StringBuffer buffer) {
    final first = _readHexCodePoint();
    if (first >= 0xD800 && first <= 0xDBFF) {
      // A high surrogate must be followed by a low surrogate escape.
      if (!_tryConsume(0x5C) || !_tryConsume(0x75)) {
        throw _fail('unpaired surrogate in string escape');
      }
      final second = _readHexCodePoint();
      if (second < 0xDC00 || second > 0xDFFF) {
        throw _fail('unpaired surrogate in string escape');
      }
      buffer.writeCharCode(first);
      buffer.writeCharCode(second);
      return;
    }
    if (first >= 0xDC00 && first <= 0xDFFF) {
      throw _fail('unpaired surrogate in string escape');
    }
    buffer.writeCharCode(first);
  }

  int _readHexCodePoint() {
    if (_offset + 4 > _text.length) throw _fail('truncated \\u escape');
    var value = 0;
    for (var i = 0; i < 4; i++) {
      final unit = _text.codeUnitAt(_offset + i);
      final digit = switch (unit) {
        >= 0x30 && <= 0x39 => unit - 0x30,
        >= 0x41 && <= 0x46 => unit - 0x41 + 10,
        >= 0x61 && <= 0x66 => unit - 0x61 + 10,
        _ => throw _fail('invalid hex digit in \\u escape'),
      };
      value = value * 16 + digit;
    }
    _offset += 4;
    return value;
  }

  int _readNumber() {
    final start = _offset;
    _tryConsume(0x2D);
    final firstDigit = _peek;
    if (firstDigit < 0x30 || firstDigit > 0x39) {
      throw _fail('expected a digit');
    }
    if (firstDigit == 0x30) {
      _offset++;
      final next = _peek;
      if (next >= 0x30 && next <= 0x39) {
        throw _fail('leading zeros are not allowed');
      }
    } else {
      while (_peek >= 0x30 && _peek <= 0x39) {
        _offset++;
      }
    }
    var floatingPoint = false;
    if (_tryConsume(0x2E)) {
      floatingPoint = true;
      if (_peek < 0x30 || _peek > 0x39) throw _fail('expected a digit after the decimal point');
      while (_peek >= 0x30 && _peek <= 0x39) {
        _offset++;
      }
    }
    if (_peek == 0x65 || _peek == 0x45) {
      floatingPoint = true;
      _offset++;
      if (_peek == 0x2B || _peek == 0x2D) _offset++;
      if (_peek < 0x30 || _peek > 0x39) throw _fail('expected a digit in the exponent');
      while (_peek >= 0x30 && _peek <= 0x39) {
        _offset++;
      }
    }
    if (floatingPoint) {
      throw _fail('floating-point numbers are not allowed (§3.3)');
    }
    final literal = _text.substring(start, _offset);
    final value = int.tryParse(literal);
    if (value == null || value < minSafeInteger || value > maxSafeInteger) {
      throw _fail('integer outside the interoperable range (§3.3)');
    }
    return value;
  }
}
