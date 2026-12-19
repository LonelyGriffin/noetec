// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/page_file_name_sanitizer.dart';
import 'package:noetec/service/page_v4_file_name.dart';

void main() {
  const pageId = '550e8400-e29b-41d4-a716-446655440000';
  const otherPageId = '660e8400-e29b-41d4-a716-446655440001';

  group('PageV4FileName.build —', () {
    test('combines the sanitized title, full page ID, and extension', () {
      expect(PageV4FileName.build('Ideas', pageId), 'Ideas.$pageId.noetec.json');
      expect(PageV4FileName.build('a/b:c*d?', pageId), 'a-b-c-d.$pageId.noetec.json');
    });

    test('equal titles with different page IDs do not collide', () {
      final first = PageV4FileName.build('Ideas', pageId);
      final second = PageV4FileName.build('Ideas', otherPageId);
      expect(first, isNot(second));
    });

    test('rejects unusable page IDs and titles', () {
      expect(() => PageV4FileName.build('Ideas', ''), throwsArgumentError);
      expect(() => PageV4FileName.build('Ideas', 'a/b'), throwsArgumentError);
      expect(() => PageV4FileName.build('Ideas', r'a\b'), throwsArgumentError);
      expect(() => PageV4FileName.build('   ', pageId), throwsA(isA<PageNameInvalidException>()));
    });
  });

  group('PageV4FileName.parse —', () {
    test('round trips titles, including titles with dots', () {
      for (final title in ['Ideas', ' notes.2026 ', 'a-b']) {
        final fileName = PageV4FileName.build(title, pageId);
        final parsed = PageV4FileName.parse(fileName);
        expect(parsed, isNotNull);
        expect(parsed!.pageId, pageId);
        expect(parsed.title, PageFileNameSanitizer.sanitize(title));
      }
    });

    test('splits on the last dot so dotted titles keep their text', () {
      final parsed = PageV4FileName.parse('my.note.$pageId.noetec.json');
      expect(parsed, isNotNull);
      expect(parsed!.title, 'my.note');
      expect(parsed.pageId, pageId);
    });

    test('returns null for names outside the v4 shape', () {
      expect(PageV4FileName.parse('Ideas.md'), isNull);
      expect(PageV4FileName.parse('Ideas.$pageId.json'), isNull);
      expect(PageV4FileName.parse('.$pageId.noetec.json'), isNull);
      expect(PageV4FileName.parse('$pageId.noetec.json'), isNull);
    });
  });

  test('documentPath stays a canonical slash-separated path', () {
    expect(PageV4FileName.documentPath('Ideas.$pageId.noetec.json'), 'pages/Ideas.$pageId.noetec.json');
  });
}
