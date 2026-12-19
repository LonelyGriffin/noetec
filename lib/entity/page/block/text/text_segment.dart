// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/foundation.dart';
import 'package:noetec/entity/page/block/text/text_format.dart';
import 'package:noetec/service/json_values.dart';

@immutable
class TextSegment {
  final String text;

  /// Wire members this version does not interpret, retained verbatim so a
  /// signed payload survives a decode→encode pass unchanged
  /// (docs/archive/contracts/sync-security-v2.md §4.2). Always empty for segments
  /// created by the editor itself.
  final Map<String, dynamic> extraFields;

  const TextSegment({required this.text, this.extraFields = const {}});

  TextSegment cloneWithText(String newText) => TextSegment(text: newText, extraFields: extraFields);

  @override
  bool operator ==(Object other) => identical(this, other) || (other is TextSegment && other.text == text && jsonDeepEquals(other.extraFields, extraFields));

  @override
  int get hashCode => Object.hash(text, jsonDeepHash(extraFields));

  @override
  String toString() => 'TextSegment(text: "$text")';
}

@immutable
class FormattedSegment extends TextSegment {
  final TextFormat format;

  const FormattedSegment({required super.text, required this.format, super.extraFields});

  @override
  FormattedSegment cloneWithText(String newText) => FormattedSegment(text: newText, format: format, extraFields: extraFields);

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is FormattedSegment && other.text == text && other.format == format && jsonDeepEquals(other.extraFields, extraFields));

  @override
  int get hashCode => Object.hash(text, format, jsonDeepHash(extraFields));

  @override
  String toString() => 'FormattedSegment(text: "$text", format: $format)';
}

@immutable
class LinkSegment extends TextSegment {
  final String url;

  /// Optional title; absent (null) and empty (`''`) titles are distinct (§3).
  final String? title;

  const LinkSegment({required super.text, required this.url, this.title, super.extraFields});

  @override
  LinkSegment cloneWithText(String newText) => LinkSegment(text: newText, url: url, title: title, extraFields: extraFields);

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is LinkSegment && other.text == text && other.url == url && other.title == title && jsonDeepEquals(other.extraFields, extraFields));

  @override
  int get hashCode => Object.hash(text, url, title, jsonDeepHash(extraFields));

  @override
  String toString() => 'LinkSegment(text: "$text", url: "$url", title: $title)';
}

@immutable
class CodeSegment extends TextSegment {
  const CodeSegment({required super.text, super.extraFields});

  @override
  CodeSegment cloneWithText(String newText) => CodeSegment(text: newText, extraFields: extraFields);

  @override
  bool operator ==(Object other) => identical(this, other) || (other is CodeSegment && other.text == text && jsonDeepEquals(other.extraFields, extraFields));

  @override
  int get hashCode => Object.hash(text, jsonDeepHash(extraFields));

  @override
  String toString() => 'CodeSegment(text: "$text")';
}

@immutable
class ImageSegment extends TextSegment {
  /// The destination URI (§3).
  final String destination;

  /// Optional title; absent (null) and empty (`''`) titles are distinct (§3).
  final String? title;

  /// Flat alt text: [text] is the alt, edited without nested inline parsing.
  const ImageSegment({required String alt, required this.destination, this.title, super.extraFields}) : super(text: alt);

  String get alt => text;

  @override
  ImageSegment cloneWithText(String newText) => ImageSegment(alt: newText, destination: destination, title: title, extraFields: extraFields);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ImageSegment && other.text == text && other.destination == destination && other.title == title && jsonDeepEquals(other.extraFields, extraFields));

  @override
  int get hashCode => Object.hash(text, destination, title, jsonDeepHash(extraFields));

  @override
  String toString() => 'ImageSegment(alt: "$text", destination: "$destination", title: "$title")';
}

/// An inline segment whose wire `type` this version does not know.
///
/// The raw wire object is preserved verbatim so a decode→encode pass never
/// changes a signed payload (sync-security-v2 §4.2) — there is no silent
/// fallback to a plain segment. The known `text` member (when present) is
/// surfaced as [text] so read-only consumers (e.g. the markdown writer's
/// plain-text fallback) still see something.
@immutable
final class UnknownWireSegment extends TextSegment {
  UnknownWireSegment({required Map<String, dynamic> raw}) : raw = Map.unmodifiable(raw), super(text: raw['text'] as String? ?? '', extraFields: raw);

  /// The received wire object, emitted back unchanged by the segment codec.
  final Map<String, dynamic> raw;

  @override
  UnknownWireSegment cloneWithText(String newText) => UnknownWireSegment(raw: {...raw, 'text': newText});

  @override
  bool operator ==(Object other) => identical(this, other) || (other is UnknownWireSegment && jsonDeepEquals(other.raw, raw));

  @override
  int get hashCode => jsonDeepHash(raw);

  @override
  String toString() => 'UnknownWireSegment(raw: $raw)';
}
