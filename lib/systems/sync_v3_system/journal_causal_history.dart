// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_authorization.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

typedef JournalSegmentLoader = Future<List<int>> Function(String nativePath);

final class JournalCausalHistory {
  JournalCausalHistory({required this.syncRoot, required this.ownStreamId, required this.ownPublicKey, required this.crypto, this.registries, JournalSegmentLoader? loader})
    : _loader = loader ?? ((path) => File(path).readAsBytes());

  final String syncRoot;
  final StreamId ownStreamId;
  final String ownPublicKey;
  final ICryptoService crypto;
  final SyncRegistriesProvider? registries;
  final JournalSegmentLoader _loader;
  final Map<String, SyncTransaction> _transactions = {};

  int segmentsRead = 0;
  int transactionsRead = 0;

  Future<void> ensure(MergeState state, ApplyResult pending) async {
    for (final id in pending.missingTransactions) {
      final tx = await _load(id);
      _recordSummary(state, tx);
    }
    for (final ref in pending.missingVersions) {
      final tx = await _load(ref.version.transactionId);
      _recordSummary(state, tx);
      _recordVersion(state, ref, tx);
    }
  }

  void _recordSummary(MergeState state, SyncTransaction tx) {
    state.recordAppliedTransaction(
      AppliedTransactionSummary(
        streamId: tx.streamId,
        seq: tx.seq,
        txId: tx.txId,
        hlcKey: tx.hlcKey,
        parents: tx.parents,
        changeCount: tx.changes.length,
        contentHash: SyncV3MergeEngine.contentHashOf(tx),
      ),
    );
  }

  Future<SyncTransaction> _load(TransactionId id) async {
    final cached = _transactions[id.canonical];
    if (cached != null) return cached;

    final streamDir = Directory(p.join(syncRoot, syncStreamsDirName, id.streamId.canonical));
    if (!await streamDir.exists()) {
      throw StateError('journal stream ${id.streamId.canonical} is unavailable for causal history');
    }
    final key = id.streamId == ownStreamId ? ownPublicKey : (await registries?.currentRegistries())?.keyForActiveStream(id.streamId);
    if (key == null) {
      throw StateError('no authorized key for journal stream ${id.streamId.canonical}');
    }
    final files = <DiscoveredSegmentFile>[];
    await for (final entity in streamDir.list()) {
      if (entity is! File) continue;
      final file = const SyncDiscovery().classifyFile(p.basename(entity.path));
      if (file != null) files.add(file);
    }
    files.sort((a, b) => segmentIdSortsAfter(a.segmentId, b.segmentId) ? -1 : 1);

    for (final file in files) {
      final bytes = await _loader(p.join(streamDir.path, file.fileName));
      segmentsRead++;
      final read = await const SegmentCodec().readAndVerify(
        bytes,
        SegmentReadRequest(streamId: id.streamId, segmentId: file.segmentId, publicKeyBase64Url: key, sealedFile: !file.isActive),
        crypto,
      );
      if (read is! SegmentReadValid) continue;
      final segment = read.segment;
      if (id.seq < segment.firstSeq || id.seq > segment.lastSeq) continue;
      for (final tx in segment.transactions) {
        _transactions[tx.txId.canonical] = tx;
      }
      final found = _transactions[id.canonical];
      if (found != null) {
        transactionsRead++;
        return found;
      }
    }
    throw StateError('transaction ${id.canonical} was not found in the verified journal');
  }

  void _recordVersion(MergeState state, CausalVersionRef ref, SyncTransaction tx) {
    final block = state.blocks[ref.blockId];
    if (block == null) return;
    final change = tx.changes[ref.version.changeIndex];
    final version = ref.version;
    final key = version.canonical;

    Object? value;
    List<ValueVersionId> base;
    FieldMergePolicy policy;
    switch (change) {
      case CreateBlockChange():
        base = const [];
        policy = FieldMergePolicy.conflict;
        value = switch (ref.field) {
          'type' => change.type,
          'content' => change.content,
          'placement' => {'parent': change.parentId, 'order': change.orderKey},
          _ => change.props?[ref.field.substring('props.'.length)],
        };
      case FieldValueChange():
        base = change.base;
        policy = FieldMergePolicyWire.parse(change.policy);
        value = change.value;
      case PlacementChange():
        base = change.base;
        policy = FieldMergePolicy.conflict;
        value = {'parent': change.parentId, 'order': change.orderKey};
      case DeletePropertyChange():
        base = change.base;
        policy = FieldMergePolicy.conflict;
        value = propDeleted;
      case DeleteBlocksChange() || ResolveStructureChange():
        return;
    }

    final family = switch (ref.field) {
      'type' => block.type,
      'content' => block.content,
      'placement' => block.placement,
      _ => block.prop(ref.field.substring('props.'.length)),
    };
    if (family.contains(version)) return;
    if (ref.field == 'placement') {
      family.versions[key] = FieldVersionRecord(version: version, value: value, base: base, policy: policy);
    } else {
      family.historical[key] = HistoricalVersionRecord(version: version, base: base, policy: policy);
    }
  }
}
