// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/service/page_file_name_sanitizer.dart';
import 'package:path/path.dart' as p;

/// Builds and parses page file names of the form
/// `<safeTitle>.<fullPageId>.noetec.json`
/// (docs/contracts/page-file-format-v4.md §1).
///
/// The full page ID makes file names unique even when titles are equal or
/// differ only by case or Unicode representation; the title is presentation
/// metadata and never part of page identity. References store IDs, not file
/// names.
class PageV4FileName {
  PageV4FileName._();

  /// File name suffix including the leading dot.
  static const String extension = '.noetec.json';

  /// Builds the flat `pages/` file name for [title] and [pageId].
  ///
  /// [pageId] must be the complete canonical page ID (nonempty, no path
  /// separators). [title] is sanitized with [PageFileNameSanitizer]; an
  /// unsanitizable title throws [PageNameInvalidException].
  static String build(String title, String pageId) {
    _validatePageId(pageId);
    return '${PageFileNameSanitizer.sanitize(title)}.$pageId$extension';
  }

  /// Splits [fileName] into its title and page ID parts, or returns `null`
  /// when [fileName] is not a well-formed v4 page file name. Titles
  /// containing dots round trip because the ID is the segment after the
  /// last dot.
  static ({String title, String pageId})? parse(String fileName) {
    if (!fileName.endsWith(extension)) return null;
    final stem = fileName.substring(0, fileName.length - extension.length);
    final separator = stem.lastIndexOf('.');
    if (separator <= 0) return null;
    final pageId = stem.substring(separator + 1);
    if (pageId.isEmpty) return null;
    return (title: stem.substring(0, separator), pageId: pageId);
  }

  /// Canonical slash-separated document path of a page file inside a vault.
  static String documentPath(String fileName) => p.posix.join('pages', fileName);

  static void _validatePageId(String pageId) {
    if (pageId.isEmpty) {
      throw ArgumentError.value(pageId, 'pageId', 'must not be empty');
    }
    if (pageId.contains('/') || pageId.contains('\\') || pageId == '.' || pageId == '..') {
      throw ArgumentError.value(pageId, 'pageId', 'must be a plain file name segment');
    }
  }
}
