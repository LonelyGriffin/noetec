// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Strict reader and deterministic writer for sync v3 transaction envelopes
// (openspec/reference/sync-transactions-v3.md §2–§3). The codec delegates to the
// shared strict JSON primitives so signing inputs and stored payloads use one
// escaping profile and one number model. Unknown optional
// members are retained verbatim; unknown required semantics (change kinds,
// policies) make the whole transaction unsupported rather than partially
// applied.

import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/strict_json.dart';

class SyncTransactionCodec {
  const SyncTransactionCodec();

  /// Canonical bytes of [transaction] (§2): the deterministic writer used for
  /// signing inputs and storage. The canonical writer already enforces safe
  /// integers and the JSON subset.
  List<int> encode(SyncTransaction transaction) =>
      canonicalJson.encode(OrderedJsonObject.of(transaction.toJson(), firstKeys: const ['format', 'version', 'stream', 'seq', 'txId', 'hlc', 'parents', 'changes']));

  /// Parses and validates one transaction (§3). Rejects malformed identities,
  /// type-confused known members, duplicate change targets, and unknown
  /// required change kinds. Unknown optional members are retained.
  SyncTransaction decode(List<int> bytes) {
    final Object? parsed;
    try {
      parsed = canonicalJson.decode(bytes);
    } on StrictJsonException catch (e) {
      throw TransactionFormatException('invalid transaction JSON: ${e.message}', e.source, e.offset);
    }
    if (parsed is! Map<String, Object?>) {
      throw TransactionFormatException('transaction must be a single JSON object');
    }
    final root = parsed;

    if (root['format'] != SyncTransaction.formatName) {
      throw TransactionFormatException('missing or unknown "format" member (expected "${SyncTransaction.formatName}")');
    }
    final version = root['version'];
    if (version is! int || version != SyncTransaction.formatVersion) {
      throw TransactionFormatException('missing or unsupported "version" member (expected integer ${SyncTransaction.formatVersion})');
    }

    final stream = root['stream'];
    if (stream is! String) {
      throw TransactionFormatException('missing or malformed "stream" member');
    }
    final StreamId streamId;
    try {
      streamId = StreamId.parse(stream);
    } on SyncIdentityException catch (e) {
      throw TransactionFormatException('malformed "stream" member: ${e.message}');
    }

    final seq = root['seq'];
    if (seq is! int || seq < 1) {
      throw TransactionFormatException('missing or malformed "seq" member (positive integer required)');
    }

    final txIdValue = root['txId'];
    if (txIdValue is! String) {
      throw TransactionFormatException('missing or malformed "txId" member');
    }
    final TransactionId txId;
    try {
      txId = TransactionId.parse(txIdValue);
    } on SyncIdentityException catch (e) {
      throw TransactionFormatException('malformed "txId" member: ${e.message}');
    }
    if (txId != TransactionId(streamId, seq)) {
      throw TransactionFormatException('"txId" does not match the "stream"/"seq" pair');
    }

    final hlcValue = root['hlc'];
    if (hlcValue is! String) {
      throw TransactionFormatException('missing or malformed "hlc" member');
    }
    try {
      Hlc.fromKey(hlcValue);
    } on FormatException catch (e) {
      throw TransactionFormatException('malformed "hlc" member: ${e.message}');
    }

    final parentsValue = root['parents'];
    if (parentsValue is! List<Object?>) {
      throw TransactionFormatException('missing or malformed "parents" member (array required)');
    }
    final parents = <TransactionId>[];
    for (final raw in parentsValue) {
      if (raw is! String) {
        throw TransactionFormatException('malformed parent transaction ID (string required)');
      }
      try {
        parents.add(TransactionId.parse(raw));
      } on SyncIdentityException catch (e) {
        throw TransactionFormatException('malformed parent transaction ID: ${e.message}');
      }
    }

    final changesValue = root['changes'];
    if (changesValue is! List<Object?>) {
      throw TransactionFormatException('missing or malformed "changes" member (array required)');
    }
    final changes = <TxChange>[];
    for (final raw in changesValue) {
      changes.add(_parseChange(raw, txId, changes.length));
    }
    validateSyncChangeSet(changes);
    if (changes.isEmpty) {
      // An empty change array is valid only for an explicitly defined
      // protocol marker (§3).
      final marker = root[SyncTransaction.protocolMarkerKey];
      if (marker is! String || marker.isEmpty) {
        throw TransactionFormatException('a transaction with an empty changes array requires an explicit protocol marker (§3)');
      }
    }

    const knownMembers = {'format', 'version', 'stream', 'seq', 'txId', 'hlc', 'parents', 'changes'};
    final extension = <String, Object?>{};
    for (final entry in root.entries) {
      if (!knownMembers.contains(entry.key)) {
        extension[entry.key] = entry.value;
      }
    }

    return SyncTransaction(streamId: streamId, seq: seq, hlcKey: hlcValue, parents: parents, changes: changes, extension: extension);
  }

  TxChange _parseChange(Object? raw, TransactionId txId, int changeIndex) {
    if (raw is! Map<String, Object?>) {
      throw TransactionFormatException('every change must be a JSON object');
    }
    final kind = raw['kind'];
    if (kind is! String || kind.isEmpty) {
      throw TransactionFormatException('change $changeIndex is missing a well-formed "kind" member');
    }
    ValueVersionId version() => _parseVersion(raw['version'], txId, changeIndex);
    List<ValueVersionId> base() => _parseBase(raw['base'], changeIndex);
    String block() => _parseBlock(raw['block'], changeIndex);
    Map<String, Object?> extensionWithout(Set<String> known) {
      final extension = <String, Object?>{};
      for (final entry in raw.entries) {
        if (!known.contains(entry.key)) {
          extension[entry.key] = entry.value;
        }
      }
      return extension;
    }

    switch (kind) {
      case 'create':
        final type = raw['type'];
        if (type is! String || type.isEmpty) {
          throw TransactionFormatException('create change $changeIndex has a malformed "type" member');
        }
        final order = raw['order'];
        if (order is! String || order.isEmpty) {
          throw TransactionFormatException('create change $changeIndex has a malformed "order" member');
        }
        _validateOrderKey(order, changeIndex);
        final content = raw.containsKey('content') ? _parseContent(raw['content'], changeIndex) : null;
        return CreateBlockChange(
          blockId: block(),
          type: type,
          parentId: _parseOptionalBlockRef(raw['parent'], changeIndex),
          orderKey: order,
          props: raw.containsKey('props') ? _parseRequiredObject(raw['props'], 'props', changeIndex) : null,
          content: content,
          extension: extensionWithout(const {'kind', 'block', 'type', 'parent', 'order', 'props', 'content'}),
        );
      case 'field':
        final field = _parseField(raw['field'], changeIndex);
        // The declared policy is validated before the value: an unknown
        // required policy makes the transaction unsupported regardless of
        // the payload shape (§3, §6).
        final policy = _parsePolicy(raw['policy'], changeIndex);
        final value = raw['value'];
        if (field == 'content') {
          validateContentValue(value, 'change $changeIndex content value');
        }
        if (field == 'type') {
          validateTypeValue(value, 'change $changeIndex type value');
        }
        return FieldValueChange(
          blockId: block(),
          field: field,
          base: base(),
          version: version(),
          value: value,
          policy: policy,
          extension: extensionWithout(const {'kind', 'block', 'field', 'base', 'version', 'value', 'policy'}),
        );
      case 'resolveField':
        final field = _parseField(raw['field'], changeIndex);
        final value = raw['value'];
        if (field == 'content') {
          validateContentValue(value, 'change $changeIndex content value');
        }
        if (field == 'type') {
          validateTypeValue(value, 'change $changeIndex type value');
        }
        return ResolveFieldChange(
          blockId: block(),
          field: field,
          base: base(),
          version: version(),
          value: value,
          policy: _parsePolicy(raw['policy'], changeIndex),
          extension: extensionWithout(const {'kind', 'block', 'field', 'base', 'version', 'value', 'policy'}),
        );
      case 'deleteProperty':
        final key = raw['key'];
        if (key is! String || key.isEmpty) {
          throw TransactionFormatException('deleteProperty change $changeIndex is missing a well-formed "key" member');
        }
        return DeletePropertyChange(blockId: block(), key: key, base: base(), version: version(), extension: extensionWithout(const {'kind', 'block', 'key', 'base', 'version'}));
      case 'placement':
        final order = raw['order'];
        if (order is! String || order.isEmpty) {
          throw TransactionFormatException('placement change $changeIndex has a malformed "order" member');
        }
        _validateOrderKey(order, changeIndex);
        return PlacementChange(
          blockId: block(),
          parentId: _parseOptionalBlockRef(raw['parent'], changeIndex),
          orderKey: order,
          base: base(),
          version: version(),
          extension: extensionWithout(const {'kind', 'block', 'parent', 'order', 'base', 'version'}),
        );
      case 'delete':
        return DeleteBlocksChange(blockId: block(), base: base(), version: version(), extension: extensionWithout(const {'kind', 'block', 'base', 'version'}));
      case 'resolveStructure':
        final acceptDelete = raw['acceptDelete'];
        final order = raw['order'];
        final hasPlacement = raw.containsKey('parent') || raw.containsKey('order');
        if (acceptDelete is! bool || (acceptDelete == false && !hasPlacement) || (acceptDelete && hasPlacement)) {
          throw TransactionFormatException('resolveStructure change $changeIndex must carry either a placement (parent/order) or "acceptDelete": true');
        }
        if (hasPlacement && (order is! String || order.isEmpty)) {
          throw TransactionFormatException('resolveStructure change $changeIndex has a malformed "order" member');
        }
        if (hasPlacement) {
          _validateOrderKey(order as String, changeIndex);
        }
        return ResolveStructureChange(
          blockId: block(),
          base: base(),
          version: version(),
          parentId: hasPlacement ? _parseOptionalBlockRef(raw['parent'], changeIndex) : null,
          orderKey: hasPlacement ? order as String : null,
          acceptDelete: acceptDelete,
          extension: extensionWithout(const {'kind', 'block', 'base', 'version', 'parent', 'order', 'acceptDelete'}),
        );
      default:
        // Unknown required change kind: unsupported, never partially applied (§3).
        throw TransactionSupportException('unsupported change kind "$kind" (change $changeIndex)');
    }
  }

  List<Object?>? _parseContent(Object? raw, int changeIndex) {
    if (raw == null) return null;
    validateContentValue(raw, 'change $changeIndex content');
    return raw as List<Object?>;
  }

  /// Validates an order key against the restricted fractional schema (§7) at
  /// the wire boundary, so malformed keys are rejected by the codec, not only
  /// during merge planning.
  void _validateOrderKey(String order, int changeIndex) {
    try {
      FractionalOrderKeys.validate(order);
    } on OrderKeyException catch (e) {
      throw TransactionFormatException('change $changeIndex has a malformed "order" member: ${e.message}');
    }
  }

  Map<String, Object?> _parseRequiredObject(Object? raw, String member, int changeIndex) {
    if (raw is! Map<String, Object?>) {
      throw TransactionFormatException('change $changeIndex has a "$member" member that is not an object');
    }
    return raw;
  }

  String _parseBlock(Object? raw, int changeIndex) {
    if (raw is! String || raw.isEmpty) {
      throw TransactionFormatException('change $changeIndex is missing a well-formed "block" member');
    }
    return raw;
  }

  String? _parseOptionalBlockRef(Object? raw, int changeIndex) {
    if (raw == null) return null;
    if (raw is! String || raw.isEmpty) {
      throw TransactionFormatException('change $changeIndex has a "parent" member that is not a block ID or null');
    }
    return raw;
  }

  String _parseField(Object? raw, int changeIndex) {
    if (raw is! String || !FieldValueChange.isValidFieldName(raw)) {
      throw TransactionFormatException('change $changeIndex has a malformed "field" member: $raw');
    }
    return raw;
  }

  String _parsePolicy(Object? raw, int changeIndex) {
    if (raw is! String || raw.isEmpty) {
      throw TransactionFormatException('change $changeIndex is missing a well-formed "policy" member');
    }
    // Only the two policies with defined deterministic semantics in this
    // version are accepted here; named specialized policies are validated
    // against the schema registry by the merge engine (§6).
    if (raw != 'conflict' && raw != 'lww') {
      throw TransactionSupportException('unsupported required policy "$raw" (change $changeIndex)');
    }
    return raw;
  }

  List<ValueVersionId> _parseBase(Object? raw, int changeIndex) {
    if (raw is! List<Object?>) {
      throw TransactionFormatException('change $changeIndex is missing a well-formed "base" member (array required)');
    }
    final base = <ValueVersionId>[];
    for (final entry in raw) {
      if (entry is! String) {
        throw TransactionFormatException('change $changeIndex has a malformed base version ID');
      }
      try {
        base.add(ValueVersionId.parse(entry));
      } on SyncIdentityException catch (e) {
        throw TransactionFormatException('change $changeIndex has a malformed base version ID: ${e.message}');
      }
    }
    return base;
  }

  ValueVersionId _parseVersion(Object? raw, TransactionId txId, int changeIndex) {
    if (raw is! String) {
      throw TransactionFormatException('change $changeIndex is missing a well-formed "version" member');
    }
    final ValueVersionId version;
    try {
      version = ValueVersionId.parse(raw);
    } on SyncIdentityException catch (e) {
      throw TransactionFormatException('change $changeIndex has a malformed "version" member: ${e.message}');
    }
    if (version.transactionId != txId) {
      throw TransactionFormatException('change $changeIndex version "$raw" does not belong to this transaction');
    }
    if (version.changeIndex != changeIndex) {
      throw TransactionFormatException('change $changeIndex version "$raw" does not match its position in the changes array');
    }
    return version;
  }
}
