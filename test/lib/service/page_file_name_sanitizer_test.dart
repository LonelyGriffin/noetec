import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/page_file_name_sanitizer.dart';

void main() {
  group('PageFileNameSanitizer —', () {
    void expectSanitized(String raw, String expected) {
      expect(PageFileNameSanitizer.sanitize(raw), expected);
    }

    test('keeps valid names untouched', () {
      expectSanitized('hello', 'hello');
      expectSanitized('my page', 'my page');
      expectSanitized('todo.noetec.json', 'todo.noetec.json');
    });

    test('replaces illegal filename characters with a dash', () {
      // Windows-illegal characters: \/:*?"<>| and ASCII control characters.
      for (final raw in ['a/b', 'a:b', r'a\b', 'a?b*', '<a|b>', 'a\nb']) {
        expectSanitized(raw, 'a-b');
      }
    });

    test('collapses repeated separators into a single dash', () {
      expectSanitized('a///b', 'a-b');
      expectSanitized('a---b', 'a-b');
    });

    test('trims surrounding whitespace and dashes', () {
      expectSanitized('  hello  ', 'hello');
      expectSanitized('/hello/', 'hello');
    });

    test('throws on a name with no content', () {
      for (final raw in ['', '   ', '///', '.', '..']) {
        expect(() => PageFileNameSanitizer.sanitize(raw), throwsA(isA<PageNameInvalidException>()), reason: 'input: "$raw"');
      }
    });

    test('prefixes Windows reserved device names in any case', () {
      for (final reserved in ['CON', 'con', 'Prn', 'AUX', 'NUL', 'COM1', 'com9', 'LPT1', 'lpt9']) {
        expectSanitized(reserved, '_$reserved');
      }
      // The reservation covers the base before the first dot.
      expectSanitized('CON.notes', '_CON.notes');
      expectSanitized('nul.txt', '_nul.txt');
      // Near-misses stay untouched.
      expectSanitized('CONS', 'CONS');
      expectSanitized('COM10', 'COM10');
      expectSanitized('console', 'console');
      expectSanitized('COM10.x', 'COM10.x');
    });
  });
}
