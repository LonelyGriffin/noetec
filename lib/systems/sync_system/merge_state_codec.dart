// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Current merge-state persistence for warm restart: current heads with
// provenance, placements, creation/identity state, tombstones, identity
// conflicts and schemas. Historical versions and transaction summaries are
// NOT cached — the verified journal supplies them on demand.
//
// The normalized cache has one hash-verified row per current block plus
// schema/identity meta rows. Incremental applies rewrite only affected blocks;
// they never re-encode journal history.
//
// The cache is a CACHE, not a second authority and not a snapshot wire
// format: a reader that finds it missing, corrupt, schema-mismatched, or
// inconsistent with the verified bytes MUST fall back to the ordinary full
// materialization — the deterministic merge rules guarantee the same state
// for the same verified set, so the fallback is always correct. The codec
// is pure and synchronous; it runs on the index worker isolate.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/systems/sync_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_system/merge_state.dart';

/// The normalized rows of the compact merge-state cache: independent
/// payloads, each separately hash-verified and replaceable, so an
/// incremental apply touches only the blocks/transactions it changed.
final class MergeStateCacheRows {
  MergeStateCacheRows({required this.schemasJson, required this.identityConflictsJson, required Map<String, String> blocks, Map<String, int> streamHeads = const {}})
    : blocks = Map.unmodifiable(blocks),
      streamHeads = Map.unmodifiable(streamHeads);

  /// The canonical JSON of the merge schema set (see [BlockSchemaRegistry]).
  final String schemasJson;

  /// The canonical JSON list of the identity conflicts.
  final String identityConflictsJson;

  /// Canonical JSON row per current block state, keyed by block ID.
  final Map<String, String> blocks;

  /// Verified stream frontiers, not transaction history.
  final Map<String, int> streamHeads;
}

/// Canonical JSON codec for the compact merge-state cache rows of
/// `.noetec/cache/index.sqlite`.
final class MergeStateCodec {
  const MergeStateCodec();

  /// Exact marker written into the merge-state cache envelope. Any other value
  /// is invalid or unsupported and causes safe full verified replay.
  static const String formatMarker = 'dev';

  /// Every cached stored value is wrapped in a ONE-LEVEL tagged union, so
  /// the decode is unambiguous for ANY strict JSON user value — including
  /// maps shaped exactly like the tags:
  /// - present value: `{'v': <the value as-is>}` (nulls and maps included);
  /// - the deleted-property sentinel: `{'d': true}`.
  /// A user value `{'d': true}` is cached as `{'v': {'d': true}}` and
  /// decodes back to the map; a user `{'v': ...}` likewise survives one
  /// unwrap. Anything else in a value position is a corrupt document.
  static const String presentTag = 'v';
  static const String deletedTag = 'd';

  /// The integrity fingerprint of a row/document: SHA-256 hex of the exact
  /// UTF-8 bytes (the same identity model as segment content hashes).
  static String hashOf(String encoded) => sha256.convert(utf8.encode(encoded)).toString();

  // ------------------------------------------------------- normalized rows

  /// Encodes [state] as independent cache rows (one per current block,
  /// plus schemas/frontiers and identity conflicts).
  MergeStateCacheRows encodeRows(MergeState state) => MergeStateCacheRows(
    schemasJson: encodeSchemasJson(state.schemas),
    identityConflictsJson: encodeIdentityConflictsJson(state),
    blocks: {for (final entry in state.blocks.entries) entry.key: encodeBlockRow(entry.value)},
    streamHeads: state.streamHeads,
  );

  /// Rebuilds a merge-state from cache [rows]. Throws [FormatException] /
  /// [StateError] on any deviation — the caller treats a thrown decode as
  /// "no cache" and falls back to full materialization.
  MergeState decodeRows(MergeStateCacheRows rows) {
    final state = MergeState(schemas: decodeSchemasJson(rows.schemasJson));
    final sortedBlockIds = rows.blocks.keys.toList()..sort();
    for (final blockId in sortedBlockIds) {
      final block = decodeBlockRow(rows.blocks[blockId]!);
      if (block.blockId != blockId) {
        throw FormatException('merge-state cache block row key $blockId carries block ${block.blockId}');
      }
      state.blocks[blockId] = block;
    }
    for (final entry in rows.streamHeads.entries) {
      state.restoreStreamHead(StreamId.parse(entry.key), entry.value);
    }
    for (final conflict in decodeIdentityConflictsJson(rows.identityConflictsJson)) {
      state.identityConflicts[conflict.blockId] = conflict;
    }
    return state;
  }

  /// The canonical JSON row of the current block state (creation state,
  /// flags, field states with tagged head values, equivalence, tombstone).
  String encodeBlockRow(BlockMergeState block) => _encodeJson(_blockSnapshot(block));

  /// The strict inverse of [encodeBlockRow].
  BlockMergeState decodeBlockRow(String encoded) => _decodeBlock(_decodeStrictMap(encoded, 'block row'));

  /// The canonical JSON of the merge schema set.
  String encodeSchemasJson(BlockSchemaRegistry schemas) => _encodeJson(schemasSnapshotOf(schemas));

  /// The strict inverse of [encodeSchemasJson].
  BlockSchemaRegistry decodeSchemasJson(String encoded) => _decodeSchemas(_decodeStrictMap(encoded, 'schemas row'));

  /// The canonical JSON list of the identity conflicts of [state].
  String encodeIdentityConflictsJson(MergeState state) => _encodeJson([for (final key in (state.identityConflicts.keys.toList()..sort())) state.identityConflicts[key]!.toJson()]);

  /// The strict inverse of [encodeIdentityConflictsJson].
  List<IdentityConflict> decodeIdentityConflictsJson(String encoded) {
    final decoded = _decodeStrict(encoded, 'identity conflicts row');
    if (decoded is! List) {
      throw const FormatException('merge-state cache identity conflicts row is not a list');
    }
    return [for (final entry in decoded) _decodeIdentityConflict(_asMap(entry, 'identity conflict entry'))];
  }

  // ------------------------------------------------------------------ encode

  /// The deterministic canonical JSON document of [state] (sorted keys, safe
  /// integers only). Diagnostics/tests only — production paths persist
  /// [encodeRows] so a mutation never rewrites the whole history.
  String encode(MergeState state) => utf8.decode(canonicalJson.encode(_snapshotOf(state)));

  /// The schema snapshot encoding shared by the document and the meta row.
  Map<String, Object?> schemasSnapshotOf(BlockSchemaRegistry schemas) => MergeState(schemas: schemas).schemasSnapshot();

  Map<String, Object?> _snapshotOf(MergeState state) => {
    'v': formatMarker,
    'schemas': state.schemasSnapshot(),
    'blocks': [for (final blockId in (state.blocks.keys.toList()..sort())) _blockSnapshot(state.blocks[blockId]!)],
    'streamHeads': state.streamHeads,
    'identityConflicts': [for (final key in (state.identityConflicts.keys.toList()..sort())) state.identityConflicts[key]!.toJson()],
  };

  Map<String, Object?> _blockSnapshot(BlockMergeState block) => {
    'block': block.blockId,
    'createVersion': block.creation.createVersion.canonical,
    // Always cached, also for identity-conflicted blocks: the creation state
    // is what duplicate-detection compares against on continued delivery.
    'creation': block.creation.state,
    'identityConflicted': block.identityConflicted,
    'retired': block.retired,
    'families': {
      'type': _fieldStateSnapshot(block.type),
      'content': _fieldStateSnapshot(block.content),
      'props': {for (final key in (block.props.keys.toList()..sort())) key: _fieldStateSnapshot(block.props[key]!)},
      'placement': _fieldStateSnapshot(block.placement),
    },
    if (block.tombstone != null)
      'tombstone': {
        'deleteVersions': [for (final version in block.tombstone!.deleteVersions) version.canonical],
        'base': [for (final base in block.tombstone!.base) base.canonical],
      },
  };

  Map<String, Object?> _fieldStateSnapshot(FieldMergeState fieldState) => {
    'heads': [...fieldState.headKeys]..sort(),
    'versions': {
      for (final key in (fieldState.versions.keys.toList()..sort()))
        key: {
          'value': _encodeValue(fieldState.versions[key]!.value),
          'base': [for (final base in fieldState.versions[key]!.base) base.canonical],
          'policy': fieldState.versions[key]!.policy.wireName,
        },
    },
    if (fieldState.equivalence.toJson().isNotEmpty) 'equivalence': fieldState.equivalence.toJson(),
  };

  /// Wraps every stored value in the tagged union (see [presentTag]).
  static Object? _encodeValue(Object? value) => identical(value, propDeleted) ? const {deletedTag: true} : {presentTag: value};

  // ------------------------------------------------------------------ decode

  /// Rebuilds the merge-state from an [encode]d document. Throws
  /// [FormatException]/[StateError] on any deviation — the caller treats a
  /// thrown decode as "no cache" and falls back to full materialization.
  MergeState decode(String encoded) {
    final decoded = _decodeStrict(encoded, 'cache document');
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('merge-state cache document is not a JSON object');
    }
    if (decoded['v'] != formatMarker) {
      throw const FormatException('merge-state cache has a missing or unsupported "v" marker (expected "dev")');
    }
    _requireExactMembers(decoded, const {'v', 'schemas', 'blocks', 'streamHeads', 'identityConflicts'}, 'cache envelope');
    final state = MergeState(schemas: _decodeSchemas(_requireMap(decoded, 'schemas')));
    final blocks = decoded['blocks'];
    if (blocks is! List) {
      throw const FormatException('merge-state cache has no block list');
    }
    for (final entry in blocks) {
      final block = _decodeBlock(_asMap(entry, 'block entry'));
      state.blocks[block.blockId] = block;
    }
    final heads = decoded['streamHeads'];
    if (heads is! Map) {
      throw const FormatException('merge-state cache has no stream frontier map');
    }
    for (final entry in heads.entries) {
      state.restoreStreamHead(StreamId.parse(entry.key as String), entry.value as int);
    }
    final conflicts = decoded['identityConflicts'];
    if (conflicts is! List) {
      throw const FormatException('merge-state cache has no identity conflict list');
    }
    for (final entry in conflicts) {
      final conflict = _decodeIdentityConflict(_asMap(entry, 'identity conflict entry'));
      state.identityConflicts[conflict.blockId] = conflict;
    }
    return state;
  }

  BlockSchemaRegistry _decodeSchemas(Map<String, Object?> json) {
    _requireExactMembers(json, const {'properties', 'conversions'}, 'schema declarations');
    final properties = json['properties'];
    if (properties is! Map) {
      throw const FormatException('merge-state cache schemas have no properties');
    }
    final schemas = <PropertySchema>[for (final entry in properties.entries) _decodePropertySchema(entry.key as String, _asMap(entry.value, 'property schema'))];
    final registry = BlockSchemaRegistry(properties: schemas);
    final conversions = json['conversions'];
    if (conversions is! List) {
      throw const FormatException('merge-state cache schemas have no conversions');
    }
    for (final entry in conversions) {
      final mapping = _asMap(entry, 'conversion mapping');
      _requireExactMembers(mapping, const {'from', 'to', 'semantics'}, 'conversion mapping');
      final semantics = mapping['semantics'];
      if (semantics != TypeConversionSemantics.preserve.name) {
        throw FormatException('merge-state cache conversion semantics "$semantics" are not supported by this build');
      }
      registry.registerConversion(TypeConversionMapping(from: _requireString(mapping, 'from'), to: _requireString(mapping, 'to')));
    }
    return registry;
  }

  PropertySchema _decodePropertySchema(String field, Map<String, Object?> schema) {
    if (!field.startsWith('props.')) {
      throw FormatException('merge-state cache schema field "$field" is not a props field');
    }
    _requireExactMembers(schema, const {'policy', 'reference'}, 'property schema');
    return PropertySchema(
      key: field.substring('props.'.length),
      policy: FieldMergePolicyWire.parse(_requireString(schema, 'policy')),
      reference: _requireBool(schema, 'reference'),
    );
  }

  BlockMergeState _decodeBlock(Map<String, Object?> json) {
    final blockId = _requireString(json, 'block');
    final createVersion = ValueVersionId.parse(_requireString(json, 'createVersion'));
    final creationState = json['creation'];
    if (creationState is! Map<String, Object?>) {
      throw FormatException('merge-state cache block $blockId has no creation state');
    }
    final block =
        BlockMergeState(
            blockId: blockId,
            creation: CreationRecord(createVersion: createVersion, state: creationState),
          )
          ..identityConflicted = json['identityConflicted'] == true
          ..retired = json['retired'] == true;
    final families = _requireMap(json, 'families');
    _decodeFieldStateInto(block.type, _requireMap(families, 'type'));
    _decodeFieldStateInto(block.content, _requireMap(families, 'content'));
    final props = families['props'];
    if (props is! Map) {
      throw FormatException('merge-state cache block $blockId has no props families');
    }
    for (final entry in props.entries) {
      _decodeFieldStateInto(block.prop(entry.key as String), _asMap(entry.value, 'props family'));
    }
    _decodeFieldStateInto(block.placement, _requireMap(families, 'placement'));
    final tombstone = json['tombstone'];
    if (tombstone != null) {
      final tomb = _asMap(tombstone, 'tombstone');
      final deleteVersions = tomb['deleteVersions'];
      if (deleteVersions is! List || deleteVersions.isEmpty) {
        throw FormatException('merge-state cache block $blockId has a tombstone without delete versions');
      }
      block.tombstone = TombstoneRecord(
        blockId: blockId,
        deleteVersion: ValueVersionId.parse(deleteVersions.first as String),
        deleteVersions: [for (final version in deleteVersions.skip(1)) ValueVersionId.parse(version as String)],
        base: _decodeVersionList(tomb, 'base'),
      );
    }
    return block;
  }

  void _decodeFieldStateInto(FieldMergeState fieldState, Map<String, Object?> json) {
    final heads = json['heads'];
    if (heads is! List) {
      throw const FormatException('merge-state cache family has no heads');
    }
    fieldState.headKeys.addAll([for (final head in heads) head as String]);
    final versions = json['versions'];
    if (versions is! Map) {
      throw const FormatException('merge-state cache family has no versions');
    }
    for (final entry in versions.entries) {
      final record = _asMap(entry.value, 'version record');
      fieldState.versions[entry.key as String] = FieldVersionRecord(
        version: ValueVersionId.parse(entry.key as String),
        value: _decodeValue(record['value']),
        base: _decodeVersionList(record, 'base'),
        policy: FieldMergePolicyWire.parse(_requireString(record, 'policy')),
      );
    }
    final historical = json['historical'];
    if (historical is Map) {
      for (final entry in historical.entries) {
        final record = _asMap(entry.value, 'historical record');
        fieldState.historical[entry.key as String] = HistoricalVersionRecord(
          version: ValueVersionId.parse(entry.key as String),
          base: _decodeVersionList(record, 'base'),
          policy: FieldMergePolicyWire.parse(_requireString(record, 'policy')),
        );
      }
    }
    final equivalence = json['equivalence'];
    if (equivalence is Map) {
      for (final entry in equivalence.entries) {
        final root = entry.key as String;
        final members = entry.value;
        if (members is! List) {
          throw const FormatException('merge-state cache equivalence class is not a list');
        }
        for (final member in members) {
          fieldState.equivalence.union(root, member as String);
        }
      }
    }
  }

  static Object? _decodeValue(Object? encoded) {
    if (encoded is! Map || encoded.length != 1) {
      throw const FormatException('merge-state cache value is not a tagged wrapper');
    }
    if (encoded.containsKey(presentTag)) {
      return encoded[presentTag];
    }
    if (encoded.containsKey(deletedTag) && encoded[deletedTag] == true) {
      return propDeleted;
    }
    throw const FormatException('merge-state cache value has an unknown tag');
  }

  List<ValueVersionId> _decodeVersionList(Map<String, Object?> json, String key) {
    final list = json[key];
    if (list is! List) {
      throw FormatException('merge-state cache entry has no "$key" list');
    }
    return [for (final entry in list) ValueVersionId.parse(entry as String)];
  }

  IdentityConflict _decodeIdentityConflict(Map<String, Object?> json) {
    final blockId = _requireString(json, 'block');
    final candidates = json['candidates'];
    if (candidates is! List) {
      throw FormatException('merge-state cache identity conflict $blockId has no candidates');
    }
    final retained = json['retained'];
    return IdentityConflict(
      blockId: blockId,
      candidates: [for (final candidate in candidates) Map<String, Object?>.from(_asMap(candidate, 'identity candidate'))],
      retained: retained is Map
          ? {
              for (final field in retained.entries)
                field.key as String: {
                  for (final version in (field.value as Map).entries) version.key as String: Map<String, Object?>.from(_asMap(version.value, 'retained version')),
                },
            }
          : const {},
    );
  }

  // ------------------------------------------------------------------ strict

  static String _encodeJson(Object? value) => utf8.decode(canonicalJson.encode(value));

  static Object? _decodeStrict(String encoded, String what) {
    try {
      return canonicalJson.decode(utf8.encode(encoded));
    } on Object catch (error) {
      throw FormatException('merge-state cache $what is not canonical JSON: $error');
    }
  }

  static Map<String, Object?> _decodeStrictMap(String encoded, String what) => _asMap(_decodeStrict(encoded, what), what);

  Map<String, Object?> _requireMap(Map<String, Object?> json, String key) => _asMap(json[key], key);

  static Map<String, Object?> _asMap(Object? value, String what) {
    if (value is Map<String, Object?>) {
      return value;
    }
    if (value is Map) {
      return Map<String, Object?>.from(value);
    }
    throw FormatException('merge-state cache $what is not a JSON object');
  }

  void _requireExactMembers(Map<String, Object?> json, Set<String> expected, String what) {
    if (json.length != expected.length || !expected.every(json.containsKey)) {
      throw FormatException('merge-state cache $what has missing or unknown members');
    }
  }

  String _requireString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String) {
      throw FormatException('merge-state cache "$key" is not a string');
    }
    return value;
  }

  bool _requireBool(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! bool) {
      throw FormatException('merge-state cache "$key" is not a boolean');
    }
    return value;
  }
}
