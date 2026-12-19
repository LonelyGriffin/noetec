// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Property schemas and merge policies for sync v3
// (docs/contracts/sync-transactions-v3.md §6, STORAGE_REDESIGN_PLAN.md §7).
// Every built-in property schema declares exactly one policy; user-defined
// properties without a specialized schema use `conflict`. LWW is reserved for
// explicitly defined technical fields: a writer cannot declare `lww` for a
// property whose schema says `conflict`.

/// The merge policies with defined deterministic semantics in this version
/// (§6). `conflict` preserves concurrent values for explicit user resolution;
/// `lww` selects by the total order of version HLC, stream ID, transaction ID,
/// and change index.
enum FieldMergePolicy { conflict, lww }

extension FieldMergePolicyWire on FieldMergePolicy {
  String get wireName => switch (this) {
    FieldMergePolicy.conflict => 'conflict',
    FieldMergePolicy.lww => 'lww',
  };

  static FieldMergePolicy parse(String wire) => switch (wire) {
    'conflict' => FieldMergePolicy.conflict,
    'lww' => FieldMergePolicy.lww,
    _ => throw ArgumentError.value(wire, 'wire', 'unknown merge policy'),
  };
}

/// One built-in property schema declaration (§6).
final class PropertySchema {
  const PropertySchema({required this.key, required this.policy, this.schemaVersion = 1, this.reference = false});

  /// The property key without the `props.` prefix.
  final String key;
  final FieldMergePolicy policy;

  /// The schema version, raised when the policy semantics change (§6).
  final int schemaVersion;

  /// Whether the property is a typed reference holding a block ID (§5,
  /// page-file-format-v4 references). Reference properties are remapped on
  /// copy; arbitrary string properties are never interpreted.
  final bool reference;
}

/// The named conversion semantics with a fully defined implementation in
/// this version (§4). `preserve` carries the block's content and properties
/// over unchanged; only such well-defined mappings may be registered — a
/// conversion is never allowed from the type pair alone.
enum TypeConversionSemantics { preserve }

/// A defined one-to-one type conversion mapping (§4): converting a block
/// from [from] to [to] is valid only when a mapping with defined content and
/// property semantics is registered. [mappingVersion] versions the mapping
/// itself.
final class TypeConversionMapping {
  const TypeConversionMapping({required this.from, required this.to, this.mappingVersion = 1, this.semantics = TypeConversionSemantics.preserve});

  final String from;
  final String to;
  final int mappingVersion;

  /// The fully defined transformation semantics; only [TypeConversionSemantics
  /// .preserve] is supported in this version.
  final TypeConversionSemantics semantics;

  String get key => '$from->$to';
}

/// The versioned schema set available to an applying reader (§6). Schemas and
/// their versions MUST be available to every reader; two readers with
/// different schema sets are not expected to converge.
final class BlockSchemaRegistry {
  BlockSchemaRegistry({List<PropertySchema> properties = const []}) {
    for (final schema in properties) {
      _properties[schema.key] = schema;
    }
  }

  /// The default registry: no specialized property schemas, so every user
  /// property follows the `conflict` policy (§6).
  factory BlockSchemaRegistry.standard() => BlockSchemaRegistry();

  final Map<String, PropertySchema> _properties = {};
  final Map<String, TypeConversionMapping> _conversions = {};

  /// Registers a defined type conversion mapping (§4). Without a registered
  /// mapping, changing a block's `type` is unsupported. Only fully defined
  /// semantics are accepted; a bare type pair never constitutes a mapping.
  void registerConversion(TypeConversionMapping mapping) {
    if (mapping.semantics != TypeConversionSemantics.preserve) {
      throw ArgumentError.value(mapping.semantics, 'semantics', 'unsupported conversion semantics; only fully defined mappings may be registered');
    }
    _conversions[mapping.key] = mapping;
  }

  /// The registered conversion between two types, or `null` when the
  /// conversion has no defined content/property mapping.
  TypeConversionMapping? conversionFor(String from, String to) => from == to ? TypeConversionMapping(from: from, to: to) : _conversions['$from->$to'];

  /// Every registered conversion, sorted deterministically.
  List<TypeConversionMapping> get conversions {
    final result = _conversions.values.toList()
      ..sort((a, b) {
        final byFrom = a.from.compareTo(b.from);
        if (byFrom != 0) return byFrom;
        final byTo = a.to.compareTo(b.to);
        if (byTo != 0) return byTo;
        return a.mappingVersion.compareTo(b.mappingVersion);
      });
    return List.unmodifiable(result);
  }

  /// The effective policy for a sync field name. `content` and `type` always
  /// use `conflict` (§4, §5, §6); `props.<key>` uses the declared schema or
  /// `conflict` for user-defined properties.
  FieldMergePolicy policyFor(String field) {
    if (field == 'content' || field == 'type') {
      return FieldMergePolicy.conflict;
    }
    if (field.startsWith('props.')) {
      return _properties[field.substring('props.'.length)]?.policy ?? FieldMergePolicy.conflict;
    }
    throw ArgumentError.value(field, 'field', 'must be "content", "type", or "props.<key>"');
  }

  /// The schema version used for a field, or `null` for fields without a
  /// specialized schema.
  int? schemaVersionFor(String field) => field.startsWith('props.') ? _properties[field.substring('props.'.length)]?.schemaVersion : null;

  List<PropertySchema> get properties => List.unmodifiable(_properties.values);

  /// Whether a property schema declares the property as a typed reference
  /// holding a block ID (§5). Only such properties are remapped on copy.
  bool isReferenceProperty(String key) => _properties[key]?.reference ?? false;
}
