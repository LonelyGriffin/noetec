// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Applies transactions atomically through a copy-on-write workspace.
// Classification depends on causal history, never arrival order or HLC.

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';

import 'package:noetec/entity/sync_tx/order_keys.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

/// How one transaction application ended.
enum ApplyStatus {
  /// All changes merged; the transaction is part of merge-state.
  applied,

  /// The exact transaction was already applied; ignored idempotently (§1, §10).
  alreadyApplied,

  /// A required causal parent or base version is unknown; the transaction is
  /// held whole and MUST NOT be partially applied (§3, §5).
  pending,

  /// Required semantics (policy/schema/conversion) are unknown or mismatched;
  /// the whole transaction is unsupported, never partially applied (§3, §6).
  unsupported,

  /// The transaction violates the protocol (fork, regression, malformed
  /// semantics); it is rejected whole.
  rejected,
}

typedef CausalVersionRef = ({String blockId, String field, ValueVersionId version});

typedef CausalHistoryResolver = Future<void> Function(MergeState state, ApplyResult pending);

final class ApplyResult {
  const ApplyResult(this.status, [this.reason, this.missingTransactions = const [], this.missingVersions = const []]);

  final ApplyStatus status;
  final String? reason;

  /// Transactions that must be loaded from the journal before retrying.
  final List<TransactionId> missingTransactions;

  /// Field versions that must be loaded from the journal before retrying.
  final List<CausalVersionRef> missingVersions;

  bool get merged => status == ApplyStatus.applied || status == ApplyStatus.alreadyApplied;

  @override
  String toString() => 'ApplyResult(${status.name}${reason == null ? '' : ', $reason'})';
}

class _TxPending implements Exception {
  _TxPending(this.reason, {this.transactions = const [], this.versions = const []});

  final String reason;
  final List<TransactionId> transactions;
  final List<CausalVersionRef> versions;
}

class _TxRejected implements Exception {
  _TxRejected(this.reason);
  final String reason;
}

class _TxUnsupported implements Exception {
  _TxUnsupported(this.reason);
  final String reason;
}

/// Applies [SyncTransaction]s to a [MergeState].
final class MergeEngine {
  final Logger _log = Logger('MergeEngine');

  /// The fork-detection fingerprint of a transaction: the SHA-256 of its
  /// canonical strict JSON. Merge-state keeps this hash in the applied
  /// summary instead of the full transaction (the journal is the history),
  /// so a same-ID-different-content re-delivery is still rejected.
  static String contentHashOf(SyncTransaction tx) => sha256.convert(utf8.encode(writeStrictJsonString(tx.toJson()))).toString();

  /// Validates and merges [transaction] into [state] as one atomic operation.
  ApplyResult apply(MergeState state, SyncTransaction transaction) {
    try {
      return _apply(state, transaction);
    } on _TxPending catch (e) {
      _log.info('transaction ${transaction.txId.canonical} pending: ${e.reason}');
      return ApplyResult(ApplyStatus.pending, e.reason, e.transactions, e.versions);
    } on _TxUnsupported catch (e) {
      _log.warning('transaction ${transaction.txId.canonical} unsupported: ${e.reason}');
      return ApplyResult(ApplyStatus.unsupported, e.reason);
    } on _TxRejected catch (e) {
      _log.warning('transaction ${transaction.txId.canonical} rejected: ${e.reason}');
      return ApplyResult(ApplyStatus.rejected, e.reason);
    } on TransactionSupportException catch (e) {
      // Unknown required semantics (change kind, policy) make the whole
      // transaction UNSUPPORTED (§3, §6) — a distinct status from a
      // malformed member, never reported as a protocol rejection.
      _log.warning('transaction ${transaction.txId.canonical} unsupported: ${e.message}');
      return ApplyResult(ApplyStatus.unsupported, e.message);
    } on FormatException catch (e) {
      // Malformed change members (order keys, identities, content shape)
      // surface as rejected transactions, never as escaping exceptions; the
      // live state is untouched (§3, §14).
      _log.warning('transaction ${transaction.txId.canonical} rejected: malformed member (${e.message})');
      return ApplyResult(ApplyStatus.rejected, 'malformed change member: ${e.message}');
    } // ignore: avoid_catching_errors
    on ArgumentError catch (e) {
      // Domain-boundary validation (constructors) reports malformed members
      // as ArgumentError; a programmatically built transaction that bypassed
      // the codec must surface the same rejected status, not crash the merge.
      _log.warning('transaction ${transaction.txId.canonical} rejected: invalid member (${e.message})');
      return ApplyResult(ApplyStatus.rejected, 'invalid change member: ${e.message}');
    }
  }

  ApplyResult _apply(MergeState state, SyncTransaction tx) {
    final txKey = tx.txId.canonical;

    final existing = state.transactions[txKey];
    if (existing != null) {
      if (existing.contentHash != contentHashOf(tx)) {
        return const ApplyResult(ApplyStatus.rejected, 'same transaction ID with different content (fork)');
      }
      return const ApplyResult(ApplyStatus.alreadyApplied);
    }

    _validateStreamPosition(state, tx);
    for (final parent in tx.parents) {
      if (!state.transactions.containsKey(parent.canonical)) {
        throw _TxPending('missing causal parent ${parent.canonical}', transactions: [parent]);
      }
    }
    try {
      validateSyncChangeSet(tx.changes);
    } on TransactionFormatException catch (e) {
      throw _TxRejected(e.message);
    }
    if (tx.changes.isEmpty) {
      final marker = tx.extension[SyncTransaction.protocolMarkerKey];
      if (marker is! String || marker.isEmpty) {
        throw _TxRejected('a transaction with an empty changes array requires an explicit protocol marker (§3)');
      }
    }

    // Plan against the live state (read-only) and stage every mutation in a
    // copy-on-write workspace; adopt only on success. On any failure the
    // workspace is discarded and the live state — touched and untouched
    // blocks alike — is exactly as before (§3).
    final workspace = TxWorkspace();

    final effects = <void Function()>[];
    final createdInTx = <String, int>{};
    for (var i = 0; i < tx.changes.length; i++) {
      final change = tx.changes[i];
      if (change is CreateBlockChange) {
        createdInTx[change.blockId] = i;
      }
    }

    // Structural parent overrides from changes earlier in this transaction,
    // so validation and cycle checks see the transaction's own intermediate
    // structure. [known] distinguishes "no override" from an override to the
    // virtual vault root (`parent == null`).
    final sameTxPlacements = <String, String?>{};
    ({bool known, String? parent}) resolveParent(String blockId) {
      if (sameTxPlacements.containsKey(blockId)) {
        return (known: true, parent: sameTxPlacements[blockId]);
      }
      final createdAt = createdInTx[blockId];
      if (createdAt != null) {
        return (known: true, parent: (tx.changes[createdAt] as CreateBlockChange).parentId);
      }
      return (known: false, parent: null);
    }

    for (var index = 0; index < tx.changes.length; index++) {
      final change = tx.changes[index];
      switch (change) {
        case CreateBlockChange():
          _planCreate(state, workspace, tx, change, index, createdInTx, effects);
        case FieldValueChange():
          _planField(state, workspace, tx, change, index, effects);
        case PlacementChange():
          _planPlacement(state, workspace, tx, change, index, resolveParent, sameTxPlacements, effects);
        case DeleteBlocksChange():
          _planDelete(state, workspace, tx, change, index, effects);
        case DeletePropertyChange():
          _planDeleteProperty(state, workspace, tx, change, index, effects);
        case ResolveStructureChange():
          _planResolveStructure(state, workspace, tx, change, index, resolveParent, effects);
      }
    }

    try {
      for (final effect in effects) {
        effect();
      }
    } on Object catch (e) {
      // The workspace is discarded; the live state is untouched (§3, §14:
      // malformed values never apply partially).
      return ApplyResult(ApplyStatus.rejected, 'application failed atomically: $e');
    }
    workspace.adopt(state);
    // Only the compact summary enters merge-state; the full transaction
    // stays in the verified journal (§11). The single write path keeps the
    // O(1) per-stream head index consistent with the transactions map.
    state.recordAppliedTransaction(
      AppliedTransactionSummary(
        streamId: tx.streamId,
        seq: tx.seq,
        txId: tx.txId,
        hlcKey: tx.hlcKey,
        parents: tx.parents,
        changeCount: tx.changes.length,
        contentHash: contentHashOf(tx),
      ),
    );
    // An edge-relevant apply rebuilds the placement-edge index now, in the
    // mutation window, not on the next read.
    state.ensurePlacementEdges();

    return const ApplyResult(ApplyStatus.applied);
  }

  /// Same-stream sequence continuity (§2, §10): a transaction references its
  /// own predecessor; a lower or equal sequence never regresses local state.
  /// O(1) through the per-stream head index — a long history must not be
  /// scanned per applied transaction.
  void _validateStreamPosition(MergeState state, SyncTransaction tx) {
    final head = state.appliedStreamHead(tx.streamId.canonical);
    if (head >= tx.seq) {
      throw _TxRejected('stream regression or fork: ${tx.txId.canonical} after seq $head');
    }
    if (tx.seq > 1) {
      final predecessor = TransactionId(tx.streamId, tx.seq - 1).canonical;
      if (!state.transactions.containsKey(predecessor)) {
        throw _TxPending('missing own-stream predecessor seq ${tx.seq - 1}', transactions: [TransactionId(tx.streamId, tx.seq - 1)]);
      }
      if (!tx.parents.any((parent) => parent.canonical == predecessor)) {
        throw _TxRejected('transaction does not reference its own predecessor');
      }
    }
  }

  // ---------------------------------------------------------------- identity

  /// A change targets an identity-conflicted block: it is retained in the
  /// conflict record (never silently applied to an arbitrary winner) and the
  /// transaction still applies. Resolutions require explicit recovery and
  /// are rejected.
  bool _routeConflicted(MergeState state, TxWorkspace workspace, SyncTransaction tx, TxChange change, int index, List<void Function()> effects) {
    final block = state.blocks[change.blockId];
    if (block == null || !block.identityConflicted) {
      return false;
    }
    if (change is ResolveStructureChange) {
      throw _TxRejected('block ${change.blockId} has an unresolved identity conflict; explicit recovery is required');
    }
    final versionKey = ValueVersionId(tx.txId, index).canonical;
    final (field, baseKeys) = switch (change) {
      CreateBlockChange() || ResolveStructureChange() => ('creation', const <String>[]),
      FieldValueChange(:final field, :final base) => (field, [for (final b in base) b.canonical]),
      DeletePropertyChange(:final field, :final base) => (field, [for (final b in base) b.canonical]),
      PlacementChange() => ('placement', [for (final b in change.base) b.canonical]),
      DeleteBlocksChange() => ('@delete', [for (final b in change.base) b.canonical]),
    };
    effects.add(() {
      final conflict = workspace.conflict(state, change.blockId);
      if (change is DeleteBlocksChange) {
        // The deletion is recorded in the conflict AND applied as retirement:
        // an isolated ID must not resurrect or skip deletion history merely
        // because the collision was discovered first (§4).
        conflict.retained.putIfAbsent('@delete', () => {})[versionKey] = {'base': baseKeys};
        final block = workspace.block(state, change.blockId);
        final incoming = TombstoneRecord(blockId: change.blockId, deleteVersion: ValueVersionId(tx.txId, index), base: change.base);
        block.tombstone = block.tombstone == null ? incoming : _mergeTombstones(block.tombstone!, incoming);
        block.retired = true;
        return;
      }
      // Metadata only (see [IdentityConflict.retained]): the value payload
      // stays in the journal, never duplicated into merge-state.
      conflict.retained.putIfAbsent(field, () => {})[versionKey] = {'base': baseKeys};
    });
    return true;
  }

  /// Registers another creation state for an already-conflicted ID (§4): the
  /// candidate joins the deterministic candidate set and is retained.
  void _addIdentityCandidate(MergeState state, TxWorkspace workspace, String blockId, Map<String, Object?> candidate, ValueVersionId createVersion, List<void Function()> effects) {
    effects.add(() {
      final existing = workspace.identityConflicts[blockId] ?? state.identityConflicts[blockId]!;
      final candidates = <String, Map<String, Object?>>{for (final c in existing.candidates) writeStrictJsonString(c): c, writeStrictJsonString(candidate): candidate};
      final sorted = candidates.values.toList()..sort((a, b) => writeStrictJsonString(a).compareTo(writeStrictJsonString(b)));
      final retained = <String, Map<String, Map<String, Object?>>>{
        for (final entry in existing.retained.entries) entry.key: {for (final inner in entry.value.entries) inner.key: Map.of(inner.value)},
      };
      retained.putIfAbsent('creation', () => {})[createVersion.canonical] = {'base': const <String>[]};
      workspace.identityConflicts[blockId] = IdentityConflict(blockId: blockId, candidates: sorted, retained: retained);
    });
  }

  /// Isolates a colliding ID and retains all prior and later versions without
  /// choosing a winner. Only causal metadata is moved, so both delivery orders
  /// converge.
  void _isolateIdentityConflict(MergeState state, TxWorkspace workspace, String blockId, Map<String, Object?> candidate, List<void Function()> effects) {
    effects.add(() {
      final block = workspace.block(state, blockId);
      final existing = workspace.identityConflicts[blockId] ?? state.identityConflicts[blockId];
      final candidates = <String, Map<String, Object?>>{
        if (existing != null)
          for (final c in existing.candidates) writeStrictJsonString(c): c
        else
          writeStrictJsonString(block.creation.state): block.creation.state,
        writeStrictJsonString(candidate): candidate,
      };
      final sortedCandidates = candidates.values.toList()..sort((a, b) => writeStrictJsonString(a).compareTo(writeStrictJsonString(b)));
      final retained = <String, Map<String, Map<String, Object?>>>{
        if (existing != null)
          for (final entry in existing.retained.entries) entry.key: {for (final inner in entry.value.entries) inner.key: Map.of(inner.value)},
      };
      for (final (field, fieldState) in block.allVersionedFields) {
        final fieldRetained = retained.putIfAbsent(field, () => {});
        for (final entry in fieldState.versions.entries) {
          fieldRetained[entry.key] = {
            'base': [for (final b in entry.value.base) b.canonical],
          };
        }
        for (final entry in fieldState.historical.entries) {
          fieldRetained[entry.key] = {
            'base': [for (final b in entry.value.base) b.canonical],
          };
        }
        fieldState.versions.clear();
        fieldState.historical.clear();
        fieldState.headKeys.clear();
      }
      // A deletion that landed before the collision stays visible in the
      // conflict record — every competing delete version, so both delivery
      // orders retain the same history.
      final tombstone = block.tombstone;
      if (tombstone != null) {
        final retainedDeletes = retained.putIfAbsent('@delete', () => {});
        for (final d in tombstone.deleteVersions) {
          retainedDeletes[d.canonical] = {
            'base': [for (final b in tombstone.base) b.canonical],
          };
        }
      }
      block.identityConflicted = true;
      workspace.identityConflicts[blockId] = IdentityConflict(blockId: blockId, candidates: sortedCandidates, retained: retained);
    });
  }

  // ---------------------------------------------------------------- creation

  void _planCreate(MergeState state, TxWorkspace workspace, SyncTransaction tx, CreateBlockChange change, int index, Map<String, int> createdInTx, List<void Function()> effects) {
    FractionalOrderKeys.validate(change.orderKey);
    final createVersion = ValueVersionId(tx.txId, index);

    final existing = state.blocks[change.blockId];
    if (existing != null) {
      if (existing.identityConflicted) {
        if (existing.creation.sameState(change.creationState())) {
          // A repeated creation with identical creation state is an
          // idempotent duplicate (§4).
          return;
        }
        // Another creation state for an already-conflicted ID: the candidate
        // is retained, never applied.
        _addIdentityCandidate(state, workspace, change.blockId, change.creationState(), createVersion, effects);
        return;
      }
      if (existing.creation.sameState(change.creationState())) {
        // A repeated creation with identical creation state is an idempotent
        // duplicate (§4).
        return;
      }
      // A global identity collision: no winner is applied. The ID is
      // isolated and every creation state is retained for explicit recovery
      // (§4).
      _isolateIdentityConflict(state, workspace, change.blockId, change.creationState(), effects);
      return;
    }

    // Parent: the virtual vault root, an existing live block, or a block
    // created earlier in this transaction. A retired parent means the new
    // block lands inside a deleted subtree: the creation applies (concurrent
    // work is never silently dropped) and the derived new-child conflict
    // surfaces it for explicit resolution (§4).
    if (change.parentId != null) {
      final parentId = change.parentId!;
      final parentCreated = createdInTx[parentId];
      final parentBlock = state.blocks[parentId];
      if (parentBlock == null && parentCreated == null) {
        throw _TxPending('creation of ${change.blockId} references unknown parent $parentId');
      }
      if (parentBlock != null && parentBlock.retired && _retirementPrecedes(state, parentBlock, tx)) {
        throw _TxRejected('creation of ${change.blockId} is placed under knowingly retired block $parentId');
      }
      // Cycle within same-transaction creations.
      if (parentCreated != null) {
        var cursor = change.parentId;
        final seen = <String>{change.blockId};
        while (cursor != null && createdInTx.containsKey(cursor)) {
          if (!seen.add(cursor)) {
            throw _TxRejected('creation cycle among same-transaction creations at $cursor');
          }
          cursor = (tx.changes[createdInTx[cursor]!] as CreateBlockChange).parentId;
        }
      }
    }

    effects.add(() {
      _materializeCreatedBlock(state, workspace, change, createVersion);
    });
  }

  void _materializeCreatedBlock(MergeState state, TxWorkspace workspace, CreateBlockChange change, ValueVersionId createVersion) {
    final block = BlockMergeState(
      blockId: change.blockId,
      creation: CreationRecord(createVersion: createVersion, state: change.creationState()),
    );
    block.type.applyFastForward(FieldVersionRecord(version: createVersion, value: change.type, base: const [], policy: FieldMergePolicy.conflict));
    block.placement.applyFastForward(
      FieldVersionRecord(version: createVersion, value: {'parent': change.parentId, 'order': change.orderKey}, base: const [], policy: FieldMergePolicy.conflict),
    );
    if (change.content != null) {
      block.content.applyFastForward(FieldVersionRecord(version: createVersion, value: change.content, base: const [], policy: FieldMergePolicy.conflict));
    }
    if (change.props != null) {
      for (final entry in change.props!.entries) {
        block
            .prop(entry.key)
            .applyFastForward(FieldVersionRecord(version: createVersion, value: entry.value, base: const [], policy: state.schemas.policyFor('props.${entry.key}')));
      }
    }
    workspace.insertBlock(block);
  }

  // ------------------------------------------------------------------ fields

  FieldMergeState _fieldStateOf(BlockMergeState block, String field) {
    return switch (field) {
      'type' => block.type,
      'content' => block.content,
      'placement' => block.placement,
      _ => block.prop(field.substring('props.'.length)),
    };
  }

  /// Read-only field-state lookup for planning: NEVER inserts into
  /// [BlockMergeState.props] — planning must not mutate the live state, and a
  /// rejected transaction must leave even the target block byte-identical.
  /// Effects re-resolve field states mutably on their workspace copy.
  FieldMergeState? _fieldStateOrNull(BlockMergeState block, String field) {
    return switch (field) {
      'type' => block.type,
      'content' => block.content,
      'placement' => block.placement,
      _ => block.props[field.substring('props.'.length)],
    };
  }

  void _validateBaseCausal(MergeState state, SyncTransaction tx, List<ValueVersionId> base, String what) {
    for (final version in base) {
      if (version.transactionId == tx.txId) {
        continue; // same-transaction bases are validated per change below
      }
      if (!state.transactions.containsKey(version.transactionId.canonical)) {
        // A base from an unknown transaction is a missing causal dependency:
        // the transaction is held whole, never treated as fast-forward.
        throw _TxPending('unknown base transaction ${version.transactionId.canonical}', transactions: [version.transactionId]);
      }
      // The incoming transaction is not recorded yet, so ancestry is checked
      // through its (already validated) parents.
      final causal = tx.parents.any((parent) => state.isAncestorTransaction(version.transactionId, parent));
      if (!causal) {
        throw _TxRejected('$what references a base from non-causal history: ${version.canonical}');
      }
    }
  }

  void _planField(MergeState state, TxWorkspace workspace, SyncTransaction tx, FieldValueChange change, int index, List<void Function()> effects) {
    if (_routeConflicted(state, workspace, tx, change, index, effects)) {
      return;
    }
    // An unknown declared policy is a transaction with unsupported required
    // semantics (§6) — distinct from a malformed member — and the whole
    // transaction is held unsupported, never partially applied (§3).
    final FieldMergePolicy policy;
    try {
      policy = FieldMergePolicyWire.parse(change.policy);
    } on ArgumentError {
      throw _TxUnsupported('declared policy "${change.policy}" is not a supported merge policy (§6)');
    }
    if (state.schemas.policyFor(change.field) != policy) {
      throw _TxUnsupported('declared policy "${change.policy}" does not match the schema for ${change.blockId}.${change.field}');
    }
    _validateBaseCausal(state, tx, change.base, 'field change for ${change.blockId}.${change.field}');

    final block = state.blocks[change.blockId];
    if (block == null) {
      throw _TxPending('unknown block ${change.blockId}');
    }
    final tombstone = block.tombstone;
    if (tombstone != null && block.retired && _retirementPrecedes(state, block, tx)) {
      throw _TxRejected('field change for ${change.blockId} targets a block retired before this transaction');
    }
    final fieldState = _fieldStateOrNull(block, change.field);
    for (final base in change.base) {
      if (fieldState == null || !_fieldStateHasVersion(state, fieldState, change.blockId, change.field, base, tx, index)) {
        throw _TxPending('unknown base ${base.canonical} for ${change.blockId}.${change.field}', versions: [(blockId: change.blockId, field: change.field, version: base)]);
      }
    }

    if (change.field == 'type') {
      _validateTypeConversion(state, fieldState, change);
    }

    final record = FieldVersionRecord(version: ValueVersionId(tx.txId, index), value: change.value, base: change.base, policy: policy);

    if (fieldState != null && fieldState.coveredByHistory(record.version)) {
      return; // already covered: idempotent re-delivery
    }
    if (fieldState == null || fieldState.headsCoveredBy(change.base)) {
      if (change is! ResolveFieldChange && (fieldState?.headKeys.length ?? 0) > 1) {
        // Only an explicit resolution may resolve a conflict; an ordinary
        // field change whose base happens to cover every competing version
        // is not a user resolution (§5.1).
        throw _TxRejected('field change for ${change.blockId}.${change.field} covers a conflict; use an explicit resolveField change');
      }
      // Fast-forward: every current competing version is covered by the
      // incoming base (§5).
      effects.add(() => _fieldStateOf(workspace.block(state, change.blockId), change.field).applyFastForward(record));
      return;
    }
    if (change is ResolveFieldChange) {
      // An explicit resolution MUST identify every resolved version (§5.1).
      throw _TxRejected('resolution for ${change.blockId}.${change.field} does not cover every competing version');
    }
    if (policy == FieldMergePolicy.lww) {
      effects.add(() => _applyLww(state, _fieldStateOf(workspace.block(state, change.blockId), change.field), record, tx));
      return;
    }
    // Conflict policy: concurrent values are retained; exactly equal values
    // become equivalent instead of a new visible alternative (§5.1). The
    // conflict is visible through the field's competing heads.
    effects.add(() {
      _fieldStateOf(workspace.block(state, change.blockId), change.field).applyConcurrent(record);
    });
  }

  /// Type conversion is valid only with a defined mapping in the schema
  /// registry (§4); an unmapped conversion is unsupported, never guessed.
  void _validateTypeConversion(MergeState state, FieldMergeState? fieldState, FieldValueChange change) {
    if (fieldState == null || fieldState.headKeys.isEmpty) {
      return;
    }
    for (final headKey in fieldState.headKeys) {
      final current = fieldState.versions[headKey]!.value;
      if (current == change.value) {
        continue;
      }
      if (current is String && state.schemas.conversionFor(current, change.value as String) == null) {
        throw _TxUnsupported('no defined conversion mapping from "$current" to "${change.value}" (§4)');
      }
    }
  }

  void _planDeleteProperty(MergeState state, TxWorkspace workspace, SyncTransaction tx, DeletePropertyChange change, int index, List<void Function()> effects) {
    if (_routeConflicted(state, workspace, tx, change, index, effects)) {
      return;
    }
    _validateBaseCausal(state, tx, change.base, 'property deletion for ${change.blockId}.${change.key}');
    final block = state.blocks[change.blockId];
    if (block == null) {
      throw _TxPending('unknown block ${change.blockId}');
    }
    if (block.retired && _retirementPrecedes(state, block, tx)) {
      throw _TxRejected('property deletion for ${change.blockId} targets a block retired before this transaction');
    }
    final fieldState = _fieldStateOrNull(block, change.field);
    for (final base in change.base) {
      if (fieldState == null || !_fieldStateHasVersion(state, fieldState, change.blockId, change.field, base, tx, index)) {
        throw _TxPending('unknown base ${base.canonical} for ${change.blockId}.${change.field}', versions: [(blockId: change.blockId, field: change.field, version: base)]);
      }
    }
    final record = FieldVersionRecord(version: ValueVersionId(tx.txId, index), value: propDeleted, base: change.base, policy: FieldMergePolicy.conflict);
    if (fieldState != null && fieldState.coveredByHistory(record.version)) {
      return;
    }
    if (fieldState == null || fieldState.headsCoveredBy(change.base)) {
      if ((fieldState?.headKeys.length ?? 0) > 1) {
        throw _TxRejected('property deletion for ${change.blockId}.${change.field} covers a conflict; resolve the conflict first');
      }
      effects.add(() => _fieldStateOf(workspace.block(state, change.blockId), change.field).applyFastForward(record));
      return;
    }
    effects.add(() {
      _fieldStateOf(workspace.block(state, change.blockId), change.field).applyConcurrent(record);
    });
  }

  bool _fieldStateHasVersion(MergeState state, FieldMergeState fieldState, String blockId, String field, ValueVersionId version, SyncTransaction tx, int currentIndex) {
    if (fieldState.contains(version)) {
      return true;
    }
    // Same-transaction references: a creation earlier in this transaction
    // establishes every initial value of the block at its own index.
    if (version.transactionId == tx.txId) {
      if (version.changeIndex >= currentIndex) {
        return false;
      }
      final earlier = tx.changes[version.changeIndex];
      return earlier is CreateBlockChange && earlier.blockId == blockId;
    }
    return false;
  }

  void _applyLww(MergeState state, FieldMergeState fieldState, FieldVersionRecord record, SyncTransaction tx) {
    final candidates = [...fieldState.headKeys, record.version.canonical];
    String hlcOf(String candidateKey) {
      final candidate = candidateKey == record.version.canonical ? record : fieldState.versions[candidateKey]!;
      return candidate.version.transactionId == tx.txId ? tx.hlcKey : (state.transactions[candidate.version.transactionId.canonical]?.hlcKey ?? '');
    }

    var winnerKey = candidates.first;
    for (final candidateKey in candidates.skip(1)) {
      final candidate = candidateKey == record.version.canonical ? record : fieldState.versions[candidateKey]!;
      final winner = winnerKey == record.version.canonical ? record : fieldState.versions[winnerKey]!;
      if (FieldMergeState.compareVersionsLww(candidate, winner, (r) => hlcOf(r.version.canonical)) > 0) {
        winnerKey = candidateKey;
      }
    }
    fieldState.applyLww(record, winnerKey);
  }

  // --------------------------------------------------------------- placement

  void _planPlacement(
    MergeState state,
    TxWorkspace workspace,
    SyncTransaction tx,
    PlacementChange change,
    int index,
    ({bool known, String? parent}) Function(String) resolveParent,
    Map<String, String?> sameTxPlacements,
    List<void Function()> effects,
  ) {
    FractionalOrderKeys.validate(change.orderKey);
    _validateBaseCausal(state, tx, change.base, 'placement change for ${change.blockId}');
    if (_routeConflicted(state, workspace, tx, change, index, effects)) {
      sameTxPlacements[change.blockId] = change.parentId;
      return;
    }

    final block = state.blocks[change.blockId];
    if (block == null) {
      throw _TxPending('unknown block ${change.blockId}');
    }
    if (block.retired && _retirementPrecedes(state, block, tx)) {
      throw _TxRejected('placement of ${change.blockId} targets a block retired before this transaction');
    }

    final placementState = block.placement;
    for (final base in change.base) {
      if (!_fieldStateHasVersion(state, placementState, change.blockId, 'placement', base, tx, index)) {
        throw _TxPending('unknown base ${base.canonical} for placement of ${change.blockId}', versions: [(blockId: change.blockId, field: 'placement', version: base)]);
      }
    }

    final record = FieldVersionRecord(
      version: ValueVersionId(tx.txId, index),
      value: {'parent': change.parentId, 'order': change.orderKey},
      base: change.base,
      policy: FieldMergePolicy.conflict,
    );

    if (placementState.coveredByHistory(record.version)) {
      return;
    }

    if (change.parentId != null) {
      final parentId = change.parentId!;
      final parent = state.blocks[parentId];
      if (parent == null && !resolveParent(parentId).known) {
        throw _TxPending('placement of ${change.blockId} references unknown parent $parentId');
      }
      // A move into a concurrently retired subtree applies (concurrent work
      // is never silently dropped) and derives a delete/move conflict (§7).
      if (parent != null && parent.retired && _retirementPrecedes(state, parent, tx)) {
        throw _TxRejected('placement of ${change.blockId} targets knowingly retired block $parentId');
      }
      final path = _cyclePath(state, change.blockId, change.parentId, resolveParent);
      if (path != null) {
        // Retain cycle participants without choosing by arrival order; the
        // displayed fallback comes from the common pre-cycle base.
        final participants = <(String, String)>[];
        for (var i = 1; i < path.length - 1; i++) {
          final holderId = path[i];
          final holder = state.blocks[holderId];
          if (holder == null || holder.placement.headKeys.length != 1) {
            continue;
          }
          final headKey = holder.placement.headKeys.single;
          final headRaw = holder.placement.versions[headKey]!.value as Map<String, Object?>;
          if (headRaw['parent'] == path[i + 1]) {
            participants.add((holderId, headKey));
          }
        }
        effects.add(() {
          final target = workspace.block(state, change.blockId).placement;
          target.applyFastForward(record);
          for (final (holderId, headKey) in participants) {
            final placement = workspace.block(state, holderId).placement;
            placement.headKeys
              ..clear()
              ..add(headKey);
            placement.markMutated();
          }
        });
        sameTxPlacements[change.blockId] = change.parentId;
        return;
      }
    }

    if (placementState.headsCoveredBy(change.base)) {
      if (placementState.headKeys.length > 1) {
        // Only an explicit structural resolution may resolve a placement
        // conflict (§7): an ordinary placement change whose base happens to
        // cover every competing version is not a user resolution.
        throw _TxRejected('placement change for ${change.blockId} covers a structural conflict; use an explicit resolveStructure change');
      }
      // Fast-forward: a placement whose base covers every competing version
      // applies cleanly (§7).
      effects.add(() => _fieldStateOf(workspace.block(state, change.blockId), 'placement').applyFastForward(record));
    } else {
      // Concurrent placement: exactly equal placements are equivalent; any
      // other difference competes as heads and derives a concurrent-placement
      // conflict displayed on the unique common base (§7).
      effects.add(() {
        _fieldStateOf(workspace.block(state, change.blockId), 'placement').applyConcurrent(record);
      });
    }
    sameTxPlacements[change.blockId] = change.parentId;
  }

  List<String>? _cyclePath(MergeState state, String blockId, String? newParent, ({bool known, String? parent}) Function(String) resolveParent) {
    final path = <String>[blockId];
    var cursor = newParent;
    final seen = <String>{blockId};
    while (cursor != null) {
      path.add(cursor);
      if (!seen.add(cursor)) {
        final start = path.indexOf(cursor);
        return path.sublist(start);
      }
      final resolved = resolveParent(cursor);
      if (resolved.known) {
        cursor = resolved.parent;
        continue;
      }
      final block = state.blocks[cursor];
      if (block == null || block.retired) {
        return null;
      }
      cursor = state.displayedParent(cursor);
    }
    return null;
  }

  // ------------------------------------------------------------------ delete

  /// Applies one independent block deletion (§4). The change retires exactly
  /// [change.blockId]; nothing else is affected. Every delete is idempotent:
  /// re-application (a recorded exact duplicate) never changes state, and an
  /// already retired block just re-confirms the retirement.
  void _planDelete(MergeState state, TxWorkspace workspace, SyncTransaction tx, DeleteBlocksChange change, int index, List<void Function()> effects) {
    _validateBaseCausal(state, tx, change.base, 'delete of ${change.blockId}');
    if (_routeConflicted(state, workspace, tx, change, index, effects)) {
      return;
    }

    final block = state.blocks[change.blockId];
    if (block == null) {
      throw _TxPending('unknown block ${change.blockId}');
    }

    // Concurrent children stay live and surface conflicts. Overlapping
    // tombstones union every delete version and base, including deletes that
    // arrive after a keep-alive resolution.
    effects.add(() {
      final target = workspace.block(state, change.blockId);
      final incoming = TombstoneRecord(blockId: change.blockId, deleteVersion: change.version, base: change.base);
      target.tombstone = target.tombstone == null ? incoming : _mergeTombstones(target.tombstone!, incoming);
      target.retired = true;
    });
  }

  /// Unions competing deletes and their bases. The smallest numeric version
  /// remains the deterministic display representative.
  TombstoneRecord _mergeTombstones(TombstoneRecord a, TombstoneRecord b) {
    final versions = <String, ValueVersionId>{for (final v in a.deleteVersions) v.canonical: v};
    for (final v in b.deleteVersions) {
      versions.putIfAbsent(v.canonical, () => v);
    }
    final base = <String, ValueVersionId>{for (final v in a.base) v.canonical: v};
    for (final v in b.base) {
      base.putIfAbsent(v.canonical, () => v);
    }
    final sortedVersions = versions.values.toList()..sort((x, y) => x.compareTo(y));
    final sortedBase = base.values.toList()..sort((x, y) => x.compareTo(y));
    return TombstoneRecord(blockId: a.blockId, deleteVersion: sortedVersions.first, deleteVersions: sortedVersions, base: sortedBase);
  }

  /// `true` when [tx] causally follows at least one of the competing
  /// deletes that retired [block] — a change built knowingly on top of the
  /// retirement. The incoming transaction's summary is only recorded after
  /// planning, so cross-stream ancestry is checked through its parents.
  bool _retirementPrecedes(MergeState state, BlockMergeState block, SyncTransaction tx) {
    final tombstone = block.tombstone!;
    return tombstone.deleteVersions.any(
      (d) => state.isAncestorTransaction(d.transactionId, tx.txId) || tx.parents.any((parent) => state.isAncestorTransaction(d.transactionId, parent)),
    );
  }

  // ------------------------------------------------- structural resolution

  void _planResolveStructure(
    MergeState state,
    TxWorkspace workspace,
    SyncTransaction tx,
    ResolveStructureChange change,
    int index,
    ({bool known, String? parent}) Function(String) resolveParent,
    List<void Function()> effects,
  ) {
    _validateBaseCausal(state, tx, change.base, 'structural resolution for ${change.blockId}');
    if (_routeConflicted(state, workspace, tx, change, index, effects)) {
      return;
    }

    final block = state.blocks[change.blockId];

    // The derived conflicts this resolution covers: every structural conflict
    // of the block whose versions are all covered by the resolution base (§7).
    final resolvable = state
        .deriveStructuralConflicts()
        .where((c) => c.blockId == change.blockId && c.versions.every((v) => _structuralVersionCovered(state, block, v, change.base)))
        .toList();
    if (resolvable.isEmpty) {
      throw _TxRejected('structural resolution for ${change.blockId} covers no structural conflict');
    }

    if (change.acceptDelete) {
      // Confirm the retirement of the resolved block only: its tombstone
      // absorbs the resolution base (a deterministic union that never uncovers
      // previously covered versions) and stays in the permanent deletion
      // history. Blocks retired by the same delete keep their own outcome.
      effects.add(() {
        final target = workspace.block(state, change.blockId);
        if (target.tombstone != null) {
          target.tombstone = target.tombstone!.withBase(change.base);
          target.retired = true;
        } else {
          target.tombstone = TombstoneRecord(blockId: change.blockId, deleteVersion: change.version, base: change.base);
          target.retired = true;
        }
      });
      return;
    }

    // Resolved placement outcome (keep alive or restore): only this block's
    // outcome changes; the permanent tombstone stays in history with the
    // resolution base merged in.
    if (block == null) {
      throw _TxPending('unknown block ${change.blockId}');
    }
    FractionalOrderKeys.validate(change.orderKey!);
    final parentId = change.parentId;
    if (parentId != null) {
      final parent = state.blocks[parentId];
      if (parent == null && !resolveParent(parentId).known) {
        throw _TxPending('resolved placement of ${change.blockId} references unknown parent $parentId');
      }
      if ((parent == null || parent.retired) && !resolveParent(parentId).known) {
        throw _TxRejected('resolved placement of ${change.blockId} targets a retired or unknown block $parentId');
      }
      if (_cyclePath(state, change.blockId, parentId, resolveParent) != null) {
        throw _TxRejected('resolved placement of ${change.blockId} would create a cycle');
      }
    }
    final record = FieldVersionRecord(version: change.version, value: {'parent': change.parentId, 'order': change.orderKey}, base: change.base, policy: FieldMergePolicy.conflict);
    effects.add(() {
      final target = workspace.block(state, change.blockId);
      if (target.tombstone != null) {
        target.tombstone = target.tombstone!.withBase(change.base);
      }
      target.retired = false;
      target.placement.applyFastForward(record);
    });
  }

  bool _structuralVersionCovered(MergeState state, BlockMergeState? block, String versionKey, List<ValueVersionId> base) {
    if (base.any((b) => b.canonical == versionKey)) {
      return true;
    }
    if (block == null) {
      return false;
    }
    final version = _tryParseVersion(versionKey);
    if (version == null) {
      return false;
    }
    return base.any((b) => block.placement.isAncestorVersion(version, b));
  }

  ValueVersionId? _tryParseVersion(String key) {
    try {
      return ValueVersionId.parse(key);
    } on FormatException {
      return null;
    }
  }

  // -------------------------------------------------------------- read views

  /// The live children of [parentId] (`null` = virtual vault root) in
  /// deterministic sibling order: fractional order keys, ties broken by
  /// placement version transaction ID (§7).
  List<String> orderedChildren(MergeState state, String? parentId) {
    final children = <({String order, ValueVersionId version, String blockId})>[];
    for (final entry in state.blocks.entries) {
      final block = entry.value;
      if (block.identityConflicted || block.retired || state.displayedParent(entry.key) != parentId) {
        continue;
      }
      final displayed = state.displayedPlacement(entry.key);
      if (displayed == null) {
        continue;
      }
      children.add((order: displayed.order, version: displayed.version, blockId: entry.key));
    }
    children.sort((a, b) => FractionalOrderKeys.comparePlacements(a.order, a.version, b.order, b.version));
    return [for (final child in children) child.blockId];
  }
}
