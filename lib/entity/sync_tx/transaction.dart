// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Vault-wide sync transaction envelope and change model
// (openspec/reference/sync-transactions.md §3–§7). Values are complete state,
// never patches. Unknown members are retained verbatim in [extension] so the
// signed bytes survive a decode→encode pass (§2, §3); [extension] MUST NOT
// use members owned by the schema — the constructors reject collisions so a
// programmatically built transaction can never become inconsistent.

import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';

/// Thrown when a transaction or change violates the current development contract.
/// [TransactionSupportException] marks a transaction whose required semantics
/// are unknown or unsupported: it MUST NOT be partially applied (§3).
class TransactionFormatException extends FormatException {
  TransactionFormatException(super.message, [super.source, super.offset]);
}

/// A transaction with unknown required semantics: an unknown change kind, an
/// unknown required policy, or a schema/policy mismatch (§3, §6). Unsupported
/// transactions are never partially applied.
class TransactionSupportException extends TransactionFormatException {
  TransactionSupportException(super.message, [super.source, super.offset]);
}

/// Marker stored as the value of a deleted property version: property
/// absence is distinct from a present `null` or an empty value (§6:
/// "Clearing a value is different from deleting its property or block").
/// The marker never appears on the wire or in JSON snapshots; codecs and the
/// snapshot writer encode deletions structurally.
const Object propDeleted = _PropDeleted();

final class _PropDeleted {
  const _PropDeleted();
}

/// Validates a rich-text content value: `null` (absent) or an array of typed
/// inline objects from the shared block/inline schema — every element is an
/// object with a non-empty string `type`.
void validateContentValue(Object? value, String what) {
  if (value == null) {
    return;
  }
  if (value is! List<Object?>) {
    throw TransactionFormatException('$what must be an array of typed inline values or null');
  }
  for (final inline in value) {
    if (inline is! Map<String, Object?>) {
      throw TransactionFormatException('$what contains an inline value that is not an object');
    }
    final type = inline['type'];
    if (type is! String || type.isEmpty) {
      throw TransactionFormatException('$what contains an inline value without a well-formed "type" member');
    }
  }
}

/// Validates a block type value: a non-empty string (§4).
void validateTypeValue(Object? value, String what) {
  if (value is! String || value.isEmpty) {
    throw TransactionFormatException('$what must be a non-empty string');
  }
}

Map<String, Object?> _checkedExtension(Map<String, Object?> extension, Set<String> knownMembers, String what) {
  final collision = extension.keys.where(knownMembers.contains).toList();
  if (collision.isNotEmpty) {
    throw ArgumentError.value(extension, 'extension', '$what extension reuses known members as keys: $collision');
  }
  return extension;
}

/// One change inside a transaction's `changes` array (§3–§7).
sealed class TxChange {
  const TxChange({this.extension = const {}});

  /// The wire discriminator (`kind`).
  String get kind;

  /// The block this change targets.
  String get blockId;

  /// Unknown members of the change object, retained verbatim (§2). MUST NOT
  /// contain members owned by the change schema.
  final Map<String, Object?> extension;

  Map<String, Object?> toJson();
}

/// Establishes a globally unique block ID with its initial type, placement,
/// content, and properties (§4). The initial values all carry the version
/// `(transactionId, changeIndex)` of this change and have an empty base;
/// the field context of later base references disambiguates them (§6).
/// Absent `props`/`content` are distinct from present empty ones.
final class CreateBlockChange extends TxChange {
  CreateBlockChange({required this.blockId, required this.type, this.parentId, required this.orderKey, this.props, this.content, Map<String, Object?> extension = const {}})
    : super(extension: _checkedExtension(extension, const {'kind', 'block', 'type', 'parent', 'order', 'props', 'content'}, 'create change')) {
    if (blockId.isEmpty) {
      throw ArgumentError.value(blockId, 'blockId', 'must not be empty');
    }
    validateTypeValue(type, 'create change type');
    validateContentValue(content, 'create change content');
  }

  @override
  final String blockId;
  final String type;

  /// Structural parent; `null` means a direct child of the virtual vault root
  /// (a page root, §4).
  final String? parentId;

  /// Initial fractional order key among its new siblings (§7).
  final String orderKey;

  /// Initial properties; `null` means the property member is absent.
  final Map<String, Object?>? props;

  /// Initial rich-text content: an array of shared-schema inline values; `null`
  /// means the content member is absent.
  final List<Object?>? content;

  /// The creation state fingerprint used for idempotent-duplicate and
  /// identity-conflict detection (§4). Absent members stay absent so two
  /// creations differing only in member presence do not compare equal.
  Map<String, Object?> creationState() => {'type': type, 'parent': parentId, 'order': orderKey, if (props != null) 'props': props, if (content != null) 'content': content};

  @override
  String get kind => 'create';

  @override
  Map<String, Object?> toJson() => {
    'kind': kind,
    'block': blockId,
    'type': type,
    'parent': parentId,
    'order': orderKey,
    if (props != null) 'props': props,
    if (content != null) 'content': content,
    ...extension,
  };
}

/// A state-based value update for one field of one block (§5). [field] is
/// `content`, `type`, or `props.<key>`. [value] is the complete new state.
/// [policy] declares the schema policy (`conflict` or `lww`); it MUST match
/// the identified schema (§6).
final class FieldValueChange extends TxChange {
  FieldValueChange({
    required this.blockId,
    required this.field,
    required this.base,
    required this.version,
    required this.value,
    required this.policy,
    Map<String, Object?> extension = const {},
  }) : super(extension: _checkedExtension(extension, const {'kind', 'block', 'field', 'base', 'version', 'value', 'policy'}, 'field change')) {
    if (blockId.isEmpty) {
      throw ArgumentError.value(blockId, 'blockId', 'must not be empty');
    }
    _validateFieldName(field);
    if (field == 'content') {
      validateContentValue(value, 'content change value');
    }
    if (field == 'type') {
      validateTypeValue(value, 'type change value');
    }
  }

  @override
  final String blockId;
  final String field;
  final List<ValueVersionId> base;
  final ValueVersionId version;
  final Object? value;
  final String policy;

  static bool isValidFieldName(String field) => field == 'content' || field == 'type' || (field.startsWith('props.') && field.length > 'props.'.length);

  static void _validateFieldName(String field) {
    if (isValidFieldName(field)) return;
    throw ArgumentError.value(field, 'field', 'must be "content", "type", or "props.<key>"');
  }

  @override
  String get kind => 'field';

  @override
  Map<String, Object?> toJson() => {
    'kind': kind,
    'block': blockId,
    'field': field,
    'base': [for (final b in base) b.canonical],
    'version': version.canonical,
    'value': value,
    'policy': policy,
    ...extension,
  };
}

/// An explicit user resolution of a value conflict (§5.1). Same shape as
/// [FieldValueChange], but unlike it the base MUST identify every resolved
/// competing version; a reader rejects a resolution that leaves competing
/// versions uncovered. Only a resolution — never an ordinary field change —
/// may resolve a multi-head conflict.
final class ResolveFieldChange extends FieldValueChange {
  ResolveFieldChange({required super.blockId, required super.field, required super.base, required super.version, required super.value, required super.policy, super.extension});

  @override
  String get kind => 'resolveField';

  @override
  Map<String, Object?> toJson() => {
    'kind': kind,
    'block': blockId,
    'field': field,
    'base': [for (final b in base) b.canonical],
    'version': version.canonical,
    'value': value,
    'policy': policy,
    ...extension,
  };
}

/// Deletes one property of a block as a versioned, conflicting value (§6):
/// absence is a first-class state distinct from a present `null` (clearing)
/// or an empty value. Concurrent edits and deletions of the same property
/// conflict like any other `conflict`-policy value.
final class DeletePropertyChange extends TxChange {
  DeletePropertyChange({required this.blockId, required this.key, required this.base, required this.version, Map<String, Object?> extension = const {}})
    : super(extension: _checkedExtension(extension, const {'kind', 'block', 'key', 'base', 'version'}, 'deleteProperty change')) {
    if (blockId.isEmpty) {
      throw ArgumentError.value(blockId, 'blockId', 'must not be empty');
    }
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'must not be empty');
    }
  }

  @override
  final String blockId;

  /// The property key without the `props.` prefix.
  final String key;
  final List<ValueVersionId> base;
  final ValueVersionId version;

  String get field => 'props.$key';

  @override
  String get kind => 'deleteProperty';

  @override
  Map<String, Object?> toJson() => {
    'kind': kind,
    'block': blockId,
    'key': key,
    'base': [for (final b in base) b.canonical],
    'version': version.canonical,
    ...extension,
  };
}

/// A versioned structural placement: structural parent plus fractional order
/// key (§7).
final class PlacementChange extends TxChange {
  PlacementChange({required this.blockId, required this.parentId, required this.orderKey, required this.base, required this.version, Map<String, Object?> extension = const {}})
    : super(extension: _checkedExtension(extension, const {'kind', 'block', 'parent', 'order', 'base', 'version'}, 'placement change')) {
    if (blockId.isEmpty) {
      throw ArgumentError.value(blockId, 'blockId', 'must not be empty');
    }
  }

  @override
  final String blockId;
  final String? parentId;
  final String orderKey;
  final List<ValueVersionId> base;
  final ValueVersionId version;

  @override
  String get kind => 'placement';

  @override
  Map<String, Object?> toJson() => {
    'kind': kind,
    'block': blockId,
    'parent': parentId,
    'order': orderKey,
    'base': [for (final b in base) b.canonical],
    'version': version.canonical,
    ...extension,
  };
}

/// Retires exactly one block, independently of every other block (§4).
/// Deleting a subtree is expressed as one delete change per block, all inside
/// one transaction, so atomicity comes from the transaction, not from a
/// shared change payload. [base] identifies the placement versions the
/// deleter saw. Blocks the deleter never saw — e.g. a child added
/// concurrently under the deleted parent — are never silently retired.
final class DeleteBlocksChange extends TxChange {
  DeleteBlocksChange({required this.blockId, required this.base, required this.version, Map<String, Object?> extension = const {}})
    : super(extension: _checkedExtension(extension, const {'kind', 'block', 'base', 'version'}, 'delete change')) {
    if (blockId.isEmpty) {
      throw ArgumentError.value(blockId, 'blockId', 'must not be empty');
    }
  }

  @override
  final String blockId;
  final List<ValueVersionId> base;
  final ValueVersionId version;

  @override
  String get kind => 'delete';

  @override
  Map<String, Object?> toJson() => {
    'kind': kind,
    'block': blockId,
    'base': [for (final b in base) b.canonical],
    'version': version.canonical,
    ...extension,
  };
}

/// An explicit user resolution of a structural conflict (§7). Exactly one
/// outcome is carried: a resolved [parentId]/[orderKey] placement (keep the
/// block alive, optionally restoring it), or [acceptDelete] confirming the
/// retirement. The resolution affects only the resolved conflict's block;
/// other blocks retired by the same delete keep their own outcome. [base]
/// MUST cover every resolved structural version.
final class ResolveStructureChange extends TxChange {
  ResolveStructureChange({
    required this.blockId,
    required this.base,
    required this.version,
    this.parentId,
    this.orderKey,
    this.acceptDelete = false,
    Map<String, Object?> extension = const {},
  }) : super(extension: _checkedExtension(extension, const {'kind', 'block', 'base', 'version', 'parent', 'order', 'acceptDelete'}, 'resolveStructure change')) {
    if (blockId.isEmpty) {
      throw ArgumentError.value(blockId, 'blockId', 'must not be empty');
    }
    if (acceptDelete) {
      if (parentId != null || orderKey != null) {
        throw ArgumentError('a structural resolution confirming deletion must not carry a placement');
      }
    } else {
      final resolvedOrder = orderKey;
      if (resolvedOrder == null) {
        throw ArgumentError('a structural resolution must carry either a placement with an orderKey or acceptDelete');
      }
      FractionalOrderKeys.validate(resolvedOrder);
    }
  }

  @override
  final String blockId;
  final List<ValueVersionId> base;
  final ValueVersionId version;

  /// Resolved placement parent (`null` = virtual vault root); only set when
  /// the block stays alive.
  final String? parentId;

  /// Resolved order key; only set when the block stays alive.
  final String? orderKey;

  /// `true` when the resolution confirms the deletion (delete/modify,
  /// delete/move, and new-child conflicts).
  final bool acceptDelete;

  @override
  String get kind => 'resolveStructure';

  @override
  Map<String, Object?> toJson() => {
    'kind': kind,
    'block': blockId,
    'base': [for (final b in base) b.canonical],
    'version': version.canonical,
    if (parentId != null || orderKey != null) ...{'parent': parentId, 'order': orderKey},
    if (acceptDelete) 'acceptDelete': true,
    ...extension,
  };
}

/// Validates the change-array constraints of §3, shared by the codec and the
/// merge engine so wire input and programmatic input obey the same rules:
///
/// - at most one change per `(blockId, field)` value;
/// - at most one placement-defining change per block (a placement change, a
///   creation — which carries the initial placement — or a structural
///   resolution);
/// - no conflicting lifecycle duplicates: a deletion of a block cannot share
///   a transaction with any other change targeting the same block.
///
/// Throws [TransactionFormatException]; callers map it to their own
/// rejection status. Validation is pure, so a violating transaction is
/// rejected atomically before anything is applied.
void validateSyncChangeSet(List<TxChange> changes) {
  final fieldTargets = <String>{};
  final placementTargets = <String>{};
  final deleteTargets = <String>{};
  final otherTargets = <String>{};

  for (final change in changes) {
    switch (change) {
      case CreateBlockChange():
        if (!placementTargets.add(change.blockId)) {
          throw TransactionFormatException('multiple placement definitions for ${change.blockId} in one transaction');
        }
        otherTargets.add(change.blockId);
      case FieldValueChange():
        final key = '${change.blockId}${change.field}';
        if (!fieldTargets.add(key)) {
          throw TransactionFormatException('duplicate change for (${change.blockId}, ${change.field})');
        }
        otherTargets.add(change.blockId);
      case DeletePropertyChange():
        final key = '${change.blockId}props.${change.key}';
        if (!fieldTargets.add(key)) {
          throw TransactionFormatException('duplicate change for (${change.blockId}, props.${change.key})');
        }
        otherTargets.add(change.blockId);
      case PlacementChange():
        if (!placementTargets.add(change.blockId)) {
          throw TransactionFormatException('multiple placement definitions for ${change.blockId} in one transaction');
        }
        otherTargets.add(change.blockId);
      case ResolveStructureChange():
        if (!placementTargets.add(change.blockId)) {
          throw TransactionFormatException('multiple placement definitions for ${change.blockId} in one transaction');
        }
        otherTargets.add(change.blockId);
      case DeleteBlocksChange():
        if (!deleteTargets.add(change.blockId)) {
          throw TransactionFormatException('duplicate deletion of ${change.blockId}');
        }
    }
  }
  for (final id in deleteTargets) {
    if (otherTargets.contains(id)) {
      throw TransactionFormatException('conflicting lifecycle changes for $id in one transaction');
    }
  }
}

/// The logical transaction envelope (§3). [hlc] is a canonical HLC key used
/// for drift warnings and deterministic tie-breaking only, never as a
/// substitute for base references (§2, §5). [parents] are direct causal
/// transaction IDs: the writer's own predecessor and optional remote causal
/// parents.
final class SyncTransaction {
  SyncTransaction({required this.streamId, required this.seq, required this.hlcKey, this.parents = const [], this.changes = const [], Map<String, Object?> extension = const {}})
    : txId = TransactionId(streamId, seq),
      extension = _checkedExtension(extension, const {'format', 'v', 'stream', 'seq', 'txId', 'hlc', 'parents', 'changes'}, 'transaction') {
    if (hlcKey.isEmpty) {
      throw ArgumentError.value(hlcKey, 'hlcKey', 'must not be empty');
    }
  }

  static const String formatName = 'noetec.transaction';
  static const String formatMarker = 'dev';

  /// Extension member that marks a transaction with an empty `changes` array
  /// as an explicitly defined protocol marker (§3); any other empty
  /// transaction is rejected.
  static const String protocolMarkerKey = 'protocolMarker';

  final StreamId streamId;
  final int seq;
  final TransactionId txId;
  final String hlcKey;
  final List<TransactionId> parents;
  final List<TxChange> changes;

  /// Unknown envelope members, retained verbatim (§3). MUST NOT contain
  /// members owned by the envelope schema.
  final Map<String, Object?> extension;

  Map<String, Object?> toJson() => {
    'format': formatName,
    'v': formatMarker,
    'stream': streamId.canonical,
    'seq': seq,
    'txId': txId.canonical,
    'hlc': hlcKey,
    'parents': [for (final parent in parents) parent.canonical],
    'changes': [for (final change in changes) change.toJson()],
    ...extension,
  };
}
