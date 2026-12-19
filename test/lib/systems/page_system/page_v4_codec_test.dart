// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/page/schema/page_document.dart';
import 'package:noetec/systems/page_system/page_v4_codec.dart';

void main() {
  const pageId = '550e8400-e29b-41d4-a716-446655440000';

  String wrap(String body) => '{"format": "noetec.page", "version": 4, "id": "$pageId", "blocks": [$body]}';

  PageDocument sampleDocument() => PageDocument(
    pageId: pageId,
    props: {'title': 'Ideas'},
    blocks: [
      PageBlock(id: 'b1', type: 'paragraph', segments: [InlineValue.text('Plain text')]),
      PageBlock(id: 'b2', type: 'task', props: {'status': 'doing'}, segments: [InlineValue.text('Task')]),
    ],
  );

  // The expected bytes use the shared escaping profile: block objects stay on
  // one physical line with no inner whitespace, nested members sorted.
  String expectedSampleBytes() =>
      '{\n'
      '  "format": "noetec.page",\n'
      '  "version": 4,\n'
      '  "id": "550e8400-e29b-41d4-a716-446655440000",\n'
      '  "props": {"title":"Ideas"},\n'
      '  "blocks": [\n'
      '    {"id":"b1","type":"paragraph","parent":null,"segments":[{"type":"text","text":"Plain text"}]},\n'
      '    {"id":"b2","type":"task","parent":null,"props":{"status":"doing"},"segments":[{"type":"text","text":"Task"}]}\n'
      '  ]\n'
      '}\n';

  group('PageV4Codec.encode —', () {
    test('emits the canonical byte form with one block per line', () {
      expect(utf8.decode(PageV4Codec.encode(sampleDocument())), expectedSampleBytes());
    });

    test('is deterministic: unchanged domain state gives identical bytes', () {
      expect(PageV4Codec.encode(sampleDocument()), PageV4Codec.encode(sampleDocument()));
    });

    test('omits absent props instead of writing a null member', () {
      final document = PageDocument(
        pageId: pageId,
        blocks: [PageBlock(id: 'b1', type: 'paragraph')],
      );
      final bytes = utf8.decode(PageV4Codec.encode(document));
      expect(bytes, isNot(contains('"props"')));
      expect(PageV4Codec.decode(PageV4Codec.encode(document)), document);
    });

    test('writes blocks in document preorder with children after parents', () {
      final document = PageDocument(
        pageId: pageId,
        blocks: [
          PageBlock(id: 'b2', type: 'paragraph', parentId: 'b1'),
          PageBlock(id: 'b1', type: 'toggle'),
          PageBlock(id: 'b3', type: 'paragraph'),
        ],
      );
      final bytes = utf8.decode(PageV4Codec.encode(document));
      expect(bytes.indexOf('"id":"b1"'), lessThan(bytes.indexOf('"id":"b2"')));
      expect(bytes.indexOf('"id":"b2"'), lessThan(bytes.indexOf('"id":"b3"')));
      // The re-read document matches the written preorder.
      expect(PageV4Codec.decode(PageV4Codec.encode(document)).blocks.map((b) => b.id).toList(), ['b1', 'b2', 'b3']);
    });
  });

  group('PageV4Codec round trip —', () {
    test('read/write preserves domain state and canonical bytes', () {
      final bytes = PageV4Codec.encode(sampleDocument());
      final decoded = PageV4Codec.decode(bytes);
      expect(decoded, sampleDocument());
      expect(PageV4Codec.encode(decoded), bytes);
    });

    test('a noncanonical external revision rewrites to the canonical bytes', () {
      final external =
          '{\n'
          '  "blocks": [\n'
          '    { "segments": [ { "text": "Plain text", "type": "text" } ], "parent": null, "type": "paragraph", "id": "b1" },\n'
          '    { "id": "b2", "props": { "status": "doing" }, "segments": [ { "type": "text", "text": "Task" } ], "type": "task", "parent": null }\n'
          '  ],\n'
          '  "id": "$pageId",\n'
          '  "version": 4,\n'
          '  "props": { "title": "Ideas" },\n'
          '  "format": "noetec.page"\n'
          '}\n';
      final decoded = PageV4Codec.decode(utf8.encode(external));
      expect(PageV4Codec.encode(decoded), PageV4Codec.encode(sampleDocument()));
    });

    test('preserves unknown envelope members, block types, inline types, and properties', () {
      final external =
          '{\n'
          '  "format": "noetec.page",\n'
          '  "version": 4,\n'
          '  "id": "$pageId",\n'
          '  "props": {"title": "Ideas", "custom-prop": {"nested": [1, 2]}},\n'
          '  "blocks": [\n'
          '    {"id": "b1", "type": "future-widget", "parent": null, "props": {"x": 1}, "segments": [{"type": "hologram", "data": {"k": "v"}}], "placement": {"view": "board", "x": 10, "y": 20}}\n'
          '  ],\n'
          '  "x-envelope": {"keep": true}\n'
          '}\n';
      final decoded = PageV4Codec.decode(utf8.encode(external));
      expect(decoded.extension, {
        'x-envelope': {'keep': true},
      });
      final block = decoded.blocks.single;
      expect(block.type, 'future-widget');
      expect(block.extension, {
        'placement': {'view': 'board', 'x': 10, 'y': 20},
      });
      expect(block.segments!.single.type, 'hologram');
      expect(block.segments!.single.fields, {
        'data': {'k': 'v'},
      });

      final rewritten = utf8.decode(PageV4Codec.encode(decoded));
      expect(rewritten, contains('"x-envelope": {"keep":true}'));
      expect(rewritten, contains('"placement":{"view":"board","x":10,"y":20}'));
      expect(rewritten, contains('"type":"hologram","data":{"k":"v"}'));
      expect(PageV4Codec.decode(PageV4Codec.encode(decoded)), decoded);
    });

    test('embedded newlines and Unicode in content survive a round trip on one physical line', () {
      final document = PageDocument(
        pageId: pageId,
        props: {'title': 'Идеи 🎉'},
        blocks: [
          PageBlock(id: 'b1', type: 'code', segments: [InlineValue.code('line1\nline2\ttabbed')]),
        ],
      );
      final bytes = PageV4Codec.encode(document);
      final decoded = PageV4Codec.decode(bytes);
      expect(decoded, document);
      expect(decoded.title, 'Идеи 🎉');
      final text = utf8.decode(bytes);
      // Control characters use the stable escaping profile, so the block
      // stays on one physical line and the output is valid per dart:convert.
      expect(text.split('\n').where((line) => line.contains('"id":"b1"')).length, 1);
      expect(jsonDecode(text)['blocks'].single['segments'].single['text'], 'line1\nline2\ttabbed');
    });

    test('decode canonicalizes non-preorder block arrays and stays stable', () {
      final external = wrap('{"id":"b2","type":"paragraph","parent":"b1"},{"id":"b1","type":"toggle"},{"id":"b3","type":"paragraph"}');
      final decoded = PageV4Codec.decode(utf8.encode(external));
      expect(decoded.blocks.map((b) => b.id).toList(), ['b1', 'b2', 'b3']);
      expect(PageV4Codec.decode(PageV4Codec.encode(decoded)), decoded);
    });

    test('a block read without a parent member keeps it absent through a rewrite', () {
      final decoded = PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph"}')));
      expect(decoded.blocks.single.parentPresent, isFalse);
      final rewritten = utf8.decode(PageV4Codec.encode(decoded));
      expect(rewritten, isNot(contains('"parent"')));
      expect(PageV4Codec.decode(PageV4Codec.encode(decoded)), decoded);
    });

    test('reference inline values keep their typed form', () {
      final document = PageDocument(
        pageId: pageId,
        blocks: [
          PageBlock(id: 'b1', type: 'paragraph', segments: [InlineValue.ref('other-page-id')]),
        ],
      );
      final decoded = PageV4Codec.decode(PageV4Codec.encode(document));
      expect(decoded.blocks.single.segments!.single, InlineValue.ref('other-page-id'));
    });
  });

  group('PageV4Codec domain boundary —', () {
    test('extension members must not collide with known members', () {
      expect(() => PageDocument(pageId: pageId, extension: {'blocks': 1}), throwsArgumentError);
      expect(() => PageBlock(id: 'b1', type: 'paragraph', extension: {'id': 'x'}), throwsArgumentError);
      expect(() => InlineValue('text', {'type': 'fake'}), throwsArgumentError);
    });

    test('a programmatically built document must satisfy the same title rule as decode', () {
      expect(() => PageDocument(pageId: pageId, props: {'title': 42}), throwsArgumentError);
      expect(PageDocument(pageId: pageId, props: {'title': null}).title, isNull);
      expect(PageDocument(pageId: pageId, props: {'title': 'Ideas'}).title, 'Ideas');
    });
  });

  group('PageV4Codec.decode rejects —', () {
    test('duplicate JSON keys and duplicate block IDs', () {
      expect(() => PageV4Codec.decode(utf8.encode('{"format":"noetec.page","format":"noetec.page"}')), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph"},{"id":"b1","type":"paragraph"}'))), throwsA(isA<FormatException>()));
    });

    test('missing parents and cycles', () {
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","parent":"missing"}'))), throwsA(isA<FormatException>()));
      expect(
        () => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","parent":"b2"},{"id":"b2","type":"paragraph","parent":"b1"}'))),
        throwsA(isA<FormatException>()),
      );
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","parent":"b1"}'))), throwsA(isA<FormatException>()));
    });

    test('a block repeating the page root ID', () {
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"$pageId","type":"paragraph"}'))), throwsA(isA<FormatException>()));
    });

    test('wrong or missing format and version', () {
      expect(() => PageV4Codec.decode(utf8.encode('{"format":"noetec.page","version":3,"id":"$pageId","blocks":[]}')), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode('{"format":"noetec.page","version":5,"id":"$pageId","blocks":[]}')), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode('{"format":"noetec.page","version":"4","id":"$pageId","blocks":[]}')), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode('{"version":4,"id":"$pageId","blocks":[]}')), throwsA(isA<FormatException>()));
    });

    test('malformed identity and type-confused known members', () {
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"","type":"paragraph"}'))), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1"}'))), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","parent":5}'))), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","props":null}'))), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","segments":"text"}'))), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","segments":["text"]}'))), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode('{"format":"noetec.page","version":4,"id":"$pageId","props":{"title":42},"blocks":[]}')), throwsA(isA<FormatException>()));
    });

    test('invalid UTF-8 and unsafe numbers', () {
      expect(() => PageV4Codec.decode([0x7B, 0x22, 0xC3, 0x28]), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","props":{"x":1.5}}'))), throwsA(isA<FormatException>()));
      expect(() => PageV4Codec.decode(utf8.encode(wrap('{"id":"b1","type":"paragraph","props":{"x":9007199254740992}}'))), throwsA(isA<FormatException>()));
    });
  });
}
