// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Test harness for sync v3: deterministic transaction factories and change
// builders. HLC keys are synthetic but canonical (`<ms>-<counter>-<8 hex>`);
// causality in tests always comes from base/parent references, never from
// HLC (openspec/reference/sync-transactions-v3.md §2, §5).

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';

final class TxFactory {
  TxFactory(String userId, String deviceId, {int? clockBase}) : streamId = StreamId(userId, deviceId), clockBase = clockBase ?? 1000000 + deviceId.hashCode.abs() % 100000;

  final StreamId streamId;
  final int clockBase;
  int _seq = 0;
  int _counter = 0;

  TransactionId get currentId => TransactionId(streamId, _seq);

  /// Builds the next transaction in this stream. [alsoParents] are remote
  /// causal parents; the own-stream predecessor is added automatically.
  SyncTransaction build(void Function(ChangeList changes) fill, {List<TransactionId> alsoParents = const [], int? hlcMs}) {
    _seq++;
    final txId = TransactionId(streamId, _seq);
    final changes = ChangeList(txId);
    fill(changes);
    final parents = <TransactionId>[if (_seq > 1) TransactionId(streamId, _seq - 1), ...alsoParents];
    final ms = hlcMs ?? clockBase + _seq * 1000;
    final key = '$ms-${(_counter++).toRadixString(16).padLeft(4, '0')}-a1b2c3d4';
    return SyncTransaction(streamId: streamId, seq: _seq, hlcKey: key, parents: parents, changes: changes.changes);
  }
}

/// Fluent change list assigning change indexes in insertion order.
final class ChangeList {
  ChangeList(this.txId);

  final TransactionId txId;
  final List<TxChange> changes = [];

  /// One shared-schema text inline value.
  static List<Map<String, Object?>> text(String value) => [
    {'type': 'text', 'text': value},
  ];

  ValueVersionId nextVersion() => ValueVersionId(txId, changes.length);

  ValueVersionId versionAt(int index) => ValueVersionId(txId, index);

  void create(String block, String type, {String? parent, String order = 'n', Map<String, Object?>? props, List<Object?>? content}) {
    changes.add(CreateBlockChange(blockId: block, type: type, parentId: parent, orderKey: order, props: props, content: content));
  }

  void field(String block, String field, {required List<ValueVersionId> base, required Object? value, String policy = 'conflict'}) {
    changes.add(FieldValueChange(blockId: block, field: field, base: base, version: nextVersion(), value: value, policy: policy));
  }

  void resolveField(String block, String field, {required List<ValueVersionId> base, required Object? value, String policy = 'conflict'}) {
    changes.add(ResolveFieldChange(blockId: block, field: field, base: base, version: nextVersion(), value: value, policy: policy));
  }

  void deleteProperty(String block, String key, {required List<ValueVersionId> base}) {
    changes.add(DeletePropertyChange(blockId: block, key: key, base: base, version: nextVersion()));
  }

  void placement(String block, {String? parent, required String order, required List<ValueVersionId> base}) {
    changes.add(PlacementChange(blockId: block, parentId: parent, orderKey: order, base: base, version: nextVersion()));
  }

  void delete(String block, {required List<ValueVersionId> base}) {
    changes.add(DeleteBlocksChange(blockId: block, base: base, version: nextVersion()));
  }

  void resolveStructure(String block, {String? parent, String? order, bool acceptDelete = false, required List<ValueVersionId> base}) {
    changes.add(ResolveStructureChange(blockId: block, base: base, version: nextVersion(), parentId: parent, orderKey: order, acceptDelete: acceptDelete));
  }
}
