// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/foundation.dart';
import 'package:noetec/entity/json_values.dart';
import 'package:noetec/entity/page/block/text/text_format.dart';

@immutable
class TextSegment {
  final String text;

  /// Wire members the current contract does not interpret, retained verbatim so a
  /// signed payload survives a decode→encode pass unchanged. Always empty for
  /// segments created by the editor itself.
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
