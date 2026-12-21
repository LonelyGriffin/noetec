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
  final MergeEngine _engine = MergeEngine();
  final Map<String, SyncTransaction> _transactions = {};

  int segmentsRead = 0;
  int transactionsRead = 0;

  Future<void> ensure(MergeState state, ApplyResult pending) async {
    final staging = state.clone();
    final visiting = <String>{};
    for (final id in pending.missingTransactions) {
      await _ensureTransaction(staging, id, visiting);
    }
    for (final ref in pending.missingVersions) {
      await _ensureVersion(staging, ref, visiting);
    }
    state.adoptHydrated(staging);
  }

  Future<void> _ensureTransaction(MergeState staging, TransactionId id, Set<String> visiting) async {
    final key = id.canonical;
    if (staging.transactions.containsKey(key)) return;

    final tx = await _load(id);
    // A compact warm-cache state already reflects transactions up to the
    // restored stream frontier; re-applying them would be a stream regression
    // and could collide with existing blocks. Only their summaries and
    // requested historical version metadata need to be re-attached.
    if (staging.appliedStreamHead(tx.streamId.canonical) >= tx.seq) {
      final missingBlocks = tx.changes.map((c) => c.blockId).where((blockId) => !staging.blocks.containsKey(blockId)).toSet();
      if (missingBlocks.isNotEmpty) {
        throw StateError('compact state is missing blocks $missingBlocks of ${id.canonical}');
      }
      _recordSummary(staging, tx);
      return;
    }

    if (!visiting.add(key)) {
      throw StateError('causal parent cycle detected at $key');
    }
    try {
      var result = _engine.apply(staging, tx);
      while (result.status == ApplyStatus.pending) {
        if (result.missingTransactions.isEmpty && result.missingVersions.isEmpty) {
          throw StateError('journal transaction $key cannot be applied: ${result.reason}');
        }
        final txCountBefore = staging.transactions.length;
        var addedVersion = false;
        for (final parent in result.missingTransactions) {
          await _ensureTransaction(staging, parent, visiting);
        }
        for (final ref in result.missingVersions) {
          if (_hasVersion(staging, ref)) continue;
          await _ensureVersion(staging, ref, visiting);
          addedVersion = true;
        }
        if (staging.transactions.length == txCountBefore && !addedVersion) {
          throw StateError('causal hydration made no progress for $key: ${result.reason}');
        }
        result = _engine.apply(staging, tx);
      }
      if (!result.merged) {
        throw StateError('journal transaction $key cannot be applied (${result.status.name}): ${result.reason}');
      }
    } finally {
      visiting.remove(key);
    }
  }

  Future<void> _ensureVersion(MergeState staging, CausalVersionRef ref, Set<String> visiting) async {
    final tx = await _load(ref.version.transactionId);
    await _ensureTransaction(staging, tx.txId, visiting);
    _recordVersion(staging, ref, tx);
    if (!_hasVersion(staging, ref)) {
      throw StateError('causal version ${ref.version.canonical} for ${ref.blockId}.${ref.field} cannot be hydrated from ${tx.txId.canonical}');
    }
  }

  bool _hasVersion(MergeState state, CausalVersionRef ref) {
    final block = state.blocks[ref.blockId];
    if (block == null) return false;
    final fieldState = switch (ref.field) {
      'type' => block.type,
      'content' => block.content,
      'placement' => block.placement,
      _ => block.props[ref.field.substring('props.'.length)],
    };
    return fieldState?.contains(ref.version) ?? false;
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
        contentHash: MergeEngine.contentHashOf(tx),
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
        if (ref.field.startsWith('props.') && !(change.props?.containsKey(ref.field.substring('props.'.length)) ?? false)) {
          return;
        }
        base = const [];
        policy = switch (ref.field) {
          'type' || 'content' || 'placement' => FieldMergePolicy.conflict,
          _ => state.schemas.policyFor(ref.field),
        };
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

    final fieldState = switch (ref.field) {
      'type' => block.type,
      'content' => block.content,
      'placement' => block.placement,
      _ => block.prop(ref.field.substring('props.'.length)),
    };
    if (fieldState.contains(version)) return;
    if (ref.field == 'placement') {
      fieldState.versions[key] = FieldVersionRecord(version: version, value: value, base: base, policy: policy);
    } else {
      fieldState.historical[key] = HistoricalVersionRecord(version: version, base: base, policy: policy);
    }
  }
}
