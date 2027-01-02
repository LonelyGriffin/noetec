// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Current-state cache codec (warm restart): the normalized rows in
// `.noetec/cache/index.sqlite` carry current heads with provenance,
// placements, creation/identity state, tombstones, identity conflicts and
// equivalence. Historical versions and transaction summaries are NOT cached:
// the verified journal supplies them on demand. Corrupt documents reject
// loudly so the worker can fall back to full materialization.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/json_values.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/sync_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_system/merge_engine.dart';
import 'package:noetec/systems/sync_system/merge_state.dart';
import 'package:noetec/systems/sync_system/merge_state_codec.dart';

import 'sync_harness.dart';

void main() {
  late MergeEngine engine;

  setUp(() {
    engine = MergeEngine();
  });

  String snapshotOf(MergeState state) => writeStrictJsonString(state.canonicalSnapshot(includeCoveredMetadata: false));

  /// A state rich enough to exercise every cached structure: a fast-forward
  /// edit series (historical metadata), a concurrent equal-value pair
  /// (equivalence), a concurrent unequal pair (a live conflict), a deleted
  /// property (the deleted sentinel), a tombstoned block, and an identity
  /// conflict.
  ({MergeState state, TxFactory alice, TxFactory bob, TransactionId bobConflict}) buildRichState() {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-2222-4000-8000-000000000002');

    final create = alice.build((c) {
      c.create('page-1', 'page', props: {'title': 'demo'});
      c.create('b1', 'paragraph', parent: 'page-1', content: ChangeList.text('v1'));
      c.create('b2', 'paragraph', parent: 'page-1', content: ChangeList.text('equal-base'));
      c.create(
        'b3',
        'paragraph',
        parent: 'page-1',
        content: ChangeList.text('conflict-base'),
        props: {
          'todo': 'x',
          'shape': const {'d': true},
          'wrapped': const {'v': 42},
          'nothing': null,
        },
      );
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);

    // Fast-forward edits: the earlier versions become historical metadata.
    final edit2 = alice.build((c) => c.field('b1', 'content', base: [ValueVersionId(create.txId, 1)], value: ChangeList.text('v2')));
    final edit3 = alice.build((c) => c.field('b1', 'content', base: [ValueVersionId(edit2.txId, 0)], value: ChangeList.text('v3')));
    expect(engine.apply(state, edit2).status, ApplyStatus.applied);
    expect(engine.apply(state, edit3).status, ApplyStatus.applied);

    // Concurrent equal values on b2: exact-value equivalence, no conflict.
    final bobBase = bob.build(
      (c) => c.field('b2', 'content', base: [ValueVersionId(create.txId, 2)], value: ChangeList.text('equal-base')),
      alsoParents: [create.txId],
    );
    expect(engine.apply(state, bobBase).status, ApplyStatus.applied);
    final bobEditEqual = bob.build((c) => c.field('b2', 'content', base: [ValueVersionId(bobBase.txId, 0)], value: ChangeList.text('same-text')));
    expect(engine.apply(state, bobEditEqual).status, ApplyStatus.applied);
    final aliceEditEqual = alice.build((c) => c.field('b2', 'content', base: [ValueVersionId(create.txId, 2)], value: ChangeList.text('same-text')));
    expect(engine.apply(state, aliceEditEqual).status, ApplyStatus.applied);

    // Concurrent UNEQUAL values on b3: a live field conflict.
    final bobConflict = bob.build(
      (c) => c.field('b3', 'content', base: [ValueVersionId(create.txId, 3)], value: ChangeList.text('bob-version')),
      alsoParents: [create.txId],
    );
    final aliceConflict = alice.build((c) => c.field('b3', 'content', base: [ValueVersionId(create.txId, 3)], value: ChangeList.text('alice-version')));
    expect(engine.apply(state, bobConflict).status, ApplyStatus.applied);
    expect(engine.apply(state, aliceConflict).status, ApplyStatus.applied);

    // A deleted property: the head value is the deleted sentinel.
    final deleteProp = alice.build((c) => c.deleteProperty('b3', 'todo', base: [ValueVersionId(create.txId, 3)]));
    expect(engine.apply(state, deleteProp).status, ApplyStatus.applied);

    // A tombstoned block.
    final deleteBlock = alice.build((c) => c.delete('b2', base: [ValueVersionId(create.txId, 2)]));
    expect(engine.apply(state, deleteBlock).status, ApplyStatus.applied);

    // An identity conflict: a second creation of an existing block ID with
    // different creation state isolates the ID.
    final clash = bob.build((c) => c.create('b1', 'heading', content: ChangeList.text('clash')));
    expect(engine.apply(state, clash).status, ApplyStatus.applied);
    return (state: state, alice: alice, bob: bob, bobConflict: bobConflict.txId);
  }

  group('merge-state cache codec —', () {
    test('encode → decode is a canonicalSnapshot identity', () {
      final rich = buildRichState();
      const codec = MergeStateCodec();
      final decoded = codec.decode(codec.encode(rich.state));
      expect(snapshotOf(decoded), snapshotOf(rich.state));
    });

    test('complete property and conversion declarations round-trip without numeric revisions', () {
      const codec = MergeStateCodec();
      final schemas = BlockSchemaRegistry(
        properties: const [PropertySchema(key: 'status', policy: FieldMergePolicy.lww, reference: true)],
      )..registerConversion(const TypeConversionMapping(from: 'paragraph', to: 'task'));
      final encoded = codec.encodeSchemasJson(schemas);
      expect(encoded, isNot(contains('schemaVersion')));
      expect(encoded, isNot(contains('mappingVersion')));
      expect(codec.encodeSchemasJson(codec.decodeSchemasJson(encoded)), encoded);

      final otherTarget = BlockSchemaRegistry()..registerConversion(const TypeConversionMapping(from: 'paragraph', to: 'heading'));
      expect(codec.encodeSchemasJson(otherTarget), isNot(encoded));

      final propertyWithNumericRevision = (jsonDecode(encoded) as Map<String, dynamic>);
      final property = (propertyWithNumericRevision['properties'] as Map<String, dynamic>)['props.status'] as Map<String, dynamic>;
      property['schemaVersion'] = 2;
      expect(() => codec.decodeSchemasJson(utf8.decode(canonicalJson.encode(propertyWithNumericRevision))), throwsFormatException);

      final mappingWithNumericRevision = (jsonDecode(encoded) as Map<String, dynamic>);
      final mapping = (mappingWithNumericRevision['conversions'] as List).single as Map<String, dynamic>;
      mapping['mappingVersion'] = 4;
      expect(() => codec.decodeSchemasJson(utf8.decode(canonicalJson.encode(mappingWithNumericRevision))), throwsFormatException);

      final unknownSemantics = (jsonDecode(encoded) as Map<String, dynamic>);
      final conversion = (unknownSemantics['conversions'] as List).single as Map<String, dynamic>;
      conversion['semantics'] = 'future-merge';
      expect(() => codec.decodeSchemasJson(utf8.decode(canonicalJson.encode(unknownSemantics))), throwsFormatException);
    });

    test('the encoded document is compact: summaries, never changes or non-head values', () {
      final rich = buildRichState();
      const codec = MergeStateCodec();
      final encoded = codec.encode(rich.state);
      // Covered field values are gone: 'v2' existed only as the demoted
      // content version; the current head value ('v3') and the live
      // conflict alternatives survive. ('v1'/'equal-base'/'conflict-base'
      // legitimately reappear inside the cached CREATION states.)
      expect(encoded, isNot(contains('v2')));
      expect(encoded, contains('same-text'), reason: 'head values are cached');
      expect(encoded, contains('alice-version'), reason: 'competing head values are cached');
      expect(encoded, contains('"d":true'), reason: 'the deleted-property sentinel is cached under its tag');
      expect(encoded, contains('"v":'), reason: 'every present value is cached under the present tag');
      expect(encoded, isNot(contains('"hash"')), reason: 'transaction summaries are not cached; the journal supplies history on demand');
      expect(encoded, isNot(contains('"hlcKey"')), reason: 'full transaction history is never cached');
      expect(MergeStateCodec.hashOf(encoded), hasLength(64));
    });

    test('marker-shaped user values, null, and the deleted sentinel round-trip unambiguously', () {
      final rich = buildRichState();
      const codec = MergeStateCodec();
      final decoded = codec.decode(codec.encode(rich.state));

      Object? headValue(FieldMergeState fieldState) => fieldState.versions[fieldState.headKeys.first]?.value;

      final originalProps = rich.state.block('b3').props;
      final decodedProps = decoded.block('b3').props;
      expect(identical(headValue(decodedProps['todo']!), propDeleted), isTrue, reason: 'the real deleted sentinel restores as the sentinel');
      expect(headValue(decodedProps['shape']!), const {'d': true}, reason: 'a user map shaped like the deleted tag is a map, never the sentinel');
      expect(headValue(decodedProps['wrapped']!), const {'v': 42}, reason: 'a user map shaped like the present tag is unwrapped exactly once');
      expect(headValue(decodedProps['nothing']!), isNull, reason: 'a wrapped null stays null (present, not absent)');
      expect(identical(headValue(originalProps['todo']!), propDeleted), isTrue);
      expect(jsonDeepEquals(headValue(originalProps['shape']!), headValue(decodedProps['shape']!)), isTrue);
      expect(jsonDeepEquals(headValue(originalProps['wrapped']!), headValue(decodedProps['wrapped']!)), isTrue);
      expect(snapshotOf(decoded), snapshotOf(rich.state), reason: 'warm and cold readers observe the same state');
    });

    test('decode rejects corrupt and foreign documents', () {
      const codec = MergeStateCodec();
      expect(() => codec.decode('not json at all'), throwsFormatException);
      expect(() => codec.decode('{"format":999}'), throwsFormatException);
      final rich = buildRichState();
      final encoded = codec.encode(rich.state);
      final envelope = jsonDecode(encoded) as Map<String, dynamic>;
      expect(envelope['v'], 'dev');
      expect(envelope.containsKey('format'), isFalse);
      for (final marker in <Object?>[2, 3, '3', null]) {
        final foreign = Map<String, dynamic>.of(envelope)..['v'] = marker;
        expect(() => codec.decode(utf8.decode(canonicalJson.encode(foreign))), throwsFormatException, reason: 'unsupported cache marker: $marker');
      }
      final numeric = Map<String, dynamic>.of(envelope)
        ..remove('v')
        ..['format'] = 3;
      expect(() => codec.decode(utf8.decode(canonicalJson.encode(numeric))), throwsFormatException);
      // A structurally broken document rejects loudly; semantic integrity of
      // an intact-structure document is the row hash's job (worker gate).
      final broken = encoded.replaceFirst('"heads"', '"headsX"');
      expect(broken, isNot(encoded));
      expect(() => codec.decode(broken), throwsFormatException);
      // Truncation rejects loudly as well.
      expect(() => codec.decode(encoded.substring(0, encoded.length ~/ 2)), throwsFormatException);
    });
  });
}
