// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Compact, deterministic result of applying a verified transaction set.
// Current heads retain values; covered versions retain only causal metadata.
// The journal remains the full history, structural conflicts are derived on
// demand, and deletion tombstones are permanent.

import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/json_values.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';

/// A head version and its value. Demoted versions keep only causal metadata.
final class FieldVersionRecord {
  FieldVersionRecord({required this.version, required this.value, required List<ValueVersionId> base, required this.policy}) : base = List.unmodifiable(base);

  final ValueVersionId version;
  final Object? value;
  final List<ValueVersionId> base;
  final FieldMergePolicy policy;
}

/// Causal metadata of a covered version. Its value remains only in the journal.
final class HistoricalVersionRecord {
  HistoricalVersionRecord({required this.version, required List<ValueVersionId> base, required this.policy}) : base = List.unmodifiable(base);

  final ValueVersionId version;
  final List<ValueVersionId> base;
  final FieldMergePolicy policy;
}

/// Applied transaction metadata needed for causality, ordering, indexing and
/// fork detection. Changes remain only in the journal.
final class AppliedTransactionSummary {
  AppliedTransactionSummary({
    required this.streamId,
    required this.seq,
    required this.txId,
    required this.hlcKey,
    required List<TransactionId> parents,
    required this.changeCount,
    required this.contentHash,
  }) : parents = List.unmodifiable(parents);

  final StreamId streamId;
  final int seq;
  final TransactionId txId;
  final String hlcKey;
  final List<TransactionId> parents;
  final int changeCount;

  /// The fork-detection fingerprint: the SHA-256 (hex) of the transaction's
  /// canonical strict JSON. A re-delivered transaction with a different hash
  /// is a fork and is rejected; the payload itself is never retained.
  final String contentHash;
}

/// Union-find over version IDs with a deterministic canonical representative
/// (the smallest canonical version ID of the class).
final class VersionEquivalence {
  final Map<String, String> _parent = {};

  VersionEquivalence clone() {
    final copy = VersionEquivalence();
    copy._parent.addAll(_parent);
    return copy;
  }

  void union(String a, String b) {
    final rootA = find(a);
    final rootB = find(b);
    if (rootA == rootB) return;
    // Deterministic: the lexicographically smaller root becomes the parent.
    if (rootA.compareTo(rootB) <= 0) {
      _parent[rootB] = rootA;
    } else {
      _parent[rootA] = rootB;
    }
  }

  String find(String key) {
    final parent = _parent[key];
    if (parent == null) return key;
    final root = find(parent);
    _parent[key] = root;
    return root;
  }

  bool equivalent(String a, String b) => find(a) == find(b);

  Map<String, Object?> toJson() {
    final classes = <String, List<String>>{};
    final keys = _parent.keys.toList()..sort();
    for (final key in keys) {
      classes.putIfAbsent(find(key), () => <String>[]).add(key);
    }
    return {for (final entry in classes.entries) entry.key: entry.value};
  }
}

/// Versions of one field or placement. Multiple uncovered heads are a conflict.
/// Covered values are evicted except for placement, whose historical parent and
/// order are needed to display common bases and cycles.
final class FieldMergeState {
  FieldMergeState({this.evictCoveredValues = true});

  /// Head records only: every key is a current head.
  final Map<String, FieldVersionRecord> versions = {};

  /// Causal metadata of covered versions, keyed by canonical version ID.
  final Map<String, HistoricalVersionRecord> historical = {};

  /// `false` for placement: covered placement versions keep their values
  /// (see the class doc).
  final bool evictCoveredValues;

  /// Monotonic stamp bumped by EVERY mutation (including the engine's
  /// direct head-key resets). MergeState's derived placement-edge index
  /// compares the stamps across an adopt, so a content-only apply — which
  /// never touches placement — does not invalidate it. In-memory
  /// only, never persisted.
  int mutationVersion = 0;

  void markMutated() => mutationVersion++;

  final VersionEquivalence equivalence = VersionEquivalence();
  final List<String> headKeys = [];

  FieldMergeState clone() {
    final copy = FieldMergeState(evictCoveredValues: evictCoveredValues)..mutationVersion = mutationVersion;
    copy.versions.addAll(versions);
    copy.historical.addAll(historical);
    copy.equivalence._parent.addAll(equivalence._parent);
    copy.headKeys.addAll(headKeys);
    return copy;
  }

  bool contains(ValueVersionId version) => versions.containsKey(version.canonical) || historical.containsKey(version.canonical);

  /// `true` when [ancestor] is [descendant], an equivalent version of it, or
  /// transitively one of its base versions (§5).
  bool isAncestorVersion(ValueVersionId ancestor, ValueVersionId descendant) => _isAncestor(ancestor.canonical, descendant.canonical, <String>{});

  /// Key-based form of [isAncestorVersion] for callers outside this library.
  bool isAncestorKey(String ancestorKey, String descendantKey) => _isAncestor(ancestorKey, descendantKey, <String>{});

  List<ValueVersionId> _baseOf(String key) => versions[key]?.base ?? historical[key]?.base ?? const <ValueVersionId>[];

  bool _isAncestor(String ancestorKey, String descendantKey, Set<String> visited) {
    // Iterative traversal: a deep linear history (tens of thousands of
    // covered versions) must not overflow the stack, and the visited guard
    // keeps a corrupted cycle in the metadata DAG from hanging the walk.
    final pending = <String>[descendantKey];
    while (pending.isNotEmpty) {
      final key = pending.removeLast();
      if (!visited.add(key)) continue;
      if (equivalence.equivalent(ancestorKey, key)) return true;
      if (!containsKey(key)) continue;
      pending.addAll([for (final base in _baseOf(key)) base.canonical]);
    }
    return false;
  }

  bool containsKey(String key) => versions.containsKey(key) || historical.containsKey(key);

  /// `true` when [version] is already present or covered by a current head.
  bool coveredByHistory(ValueVersionId version) => headKeys.any((head) => _isAncestor(version.canonical, head, <String>{}));

  /// `true` when head [headKey] is covered by [base] (§5).
  bool headCoveredBy(String headKey, List<ValueVersionId> base) => base.any((b) => _isAncestor(headKey, b.canonical, <String>{}));

  /// `true` when every current competing head is covered by [base] (§5).
  bool headsCoveredBy(List<ValueVersionId> base) => headKeys.every((headKey) => headCoveredBy(headKey, base));

  /// Demotes [record]: it stops being a head and, with eviction enabled,
  /// keeps only its causal metadata.
  void _demote(FieldVersionRecord record) {
    if (!evictCoveredValues) return;
    final key = record.version.canonical;
    versions.remove(key);
    historical[key] = HistoricalVersionRecord(version: record.version, base: record.base, policy: record.policy);
  }

  /// Records a new version and makes it the single head.
  void applyFastForward(FieldVersionRecord record) {
    markMutated();
    final key = record.version.canonical;
    for (final headKey in headKeys) {
      if (headKey != key) _demote(versions[headKey]!);
    }
    versions[key] = record;
    historical.remove(key);
    headKeys
      ..clear()
      ..add(key);
  }

  /// Records a concurrent version. When its value is exactly equal under the
  /// shared canonical domain comparison to an existing head, the versions
  /// become equivalent and no additional visible alternative is created
  /// (§5.1); only exactly equal values are ever unioned. Otherwise the
  /// version joins the competing heads.
  bool applyConcurrent(FieldVersionRecord record) {
    markMutated();
    versions[record.version.canonical] = record;
    for (final headKey in headKeys) {
      final head = versions[headKey]!;
      if (jsonDeepEquals(head.value, record.value)) {
        equivalence.union(headKey, record.version.canonical);
        _demote(record);
        return false;
      }
    }
    headKeys.add(record.version.canonical);
    headKeys.sort();
    return true;
  }

  /// The LWW outcome (§6): [incoming] competes with the current heads and
  /// [winnerKey] (one of them or the incoming version itself) becomes the
  /// single head; every displaced version is demoted. The caller resolves the
  /// winner's HLC through the applying transaction (the applying transaction
  /// is not recorded in merge-state yet).
  void applyLww(FieldVersionRecord incoming, String winnerKey) {
    markMutated();
    versions[incoming.version.canonical] = incoming;
    final winner = versions[winnerKey]!;
    if (winnerKey != incoming.version.canonical) {
      // The incoming version lost to a current head: it is covered history.
      _demote(incoming);
    }
    applyFastForward(winner);
  }

  /// The deterministic LWW total order of §6: version HLC, stream ID,
  /// transaction ID, change index. [hlcOf] resolves a version's transaction
  /// HLC key; the applying transaction is not recorded in merge-state yet, so
  /// the caller resolves its own HLC directly. HLCs are compared as parsed
  /// values — lexical string comparison would order `999999` above
  /// `1000000`.
  static int compareVersionsLww(FieldVersionRecord a, FieldVersionRecord b, String Function(FieldVersionRecord) hlcOf) {
    var result = Hlc.fromKey(hlcOf(a)).compareTo(Hlc.fromKey(hlcOf(b)));
    if (result != 0) return result;
    result = a.version.transactionId.streamId.compareTo(b.version.transactionId.streamId);
    if (result != 0) return result;
    result = a.version.transactionId.compareTo(b.version.transactionId);
    if (result != 0) return result;
    return a.version.changeIndex.compareTo(b.version.changeIndex);
  }
}

/// Permanent deletion record; keep-alive changes only [BlockMergeState.retired].
/// Every competing delete is retained in [deleteVersions]. [deleteVersion] is
/// the smallest deterministic representative. Keep-alive must cover them all.
final class TombstoneRecord {
  TombstoneRecord({required this.blockId, required ValueVersionId deleteVersion, List<ValueVersionId>? deleteVersions, required List<ValueVersionId> base})
    : deleteVersions = List.unmodifiable(_normalizeVersions(deleteVersion, deleteVersions)),
      base = List.unmodifiable(base);

  static List<ValueVersionId> _normalizeVersions(ValueVersionId primary, List<ValueVersionId>? extra) {
    final byKey = <String, ValueVersionId>{primary.canonical: primary};
    for (final version in extra ?? const <ValueVersionId>[]) {
      byKey.putIfAbsent(version.canonical, () => version);
    }
    // Sorted by ValueVersionId.compareTo: the numeric transaction sequence
    // and change index, never the lexical canonical string (which would
    // order "#10" before "#2").
    return byKey.values.toList()..sort((a, b) => a.compareTo(b));
  }

  final String blockId;

  /// Every competing delete version of this block, sorted by
  /// [ValueVersionId.compareTo].
  final List<ValueVersionId> deleteVersions;

  /// The deterministic primary delete version (the smallest entry of
  /// [deleteVersions]) used for display, the derived index, and causal
  /// checks that need one representative.
  ValueVersionId get deleteVersion => deleteVersions.first;

  final List<ValueVersionId> base;

  TombstoneRecord withBase(List<ValueVersionId> newBase) {
    final merged = {for (final b in base) b.canonical: b};
    for (final b in newBase) {
      merged.putIfAbsent(b.canonical, () => b);
    }
    final result = merged.values.toList()..sort((a, b) => a.compareTo(b));
    return TombstoneRecord(blockId: blockId, deleteVersion: deleteVersion, deleteVersions: deleteVersions, base: result);
  }
}

/// The creation state retained for idempotent-duplicate detection (§4).
final class CreationRecord {
  CreationRecord({required this.createVersion, required Map<String, Object?> state}) : state = Map.unmodifiable(state);

  final ValueVersionId createVersion;
  final Map<String, Object?> state;

  bool sameState(Map<String, Object?> other) => jsonDeepEquals(state, other);
}

/// Merge state of one block.
final class BlockMergeState {
  BlockMergeState({required this.blockId, required this.creation});

  final String blockId;
  final CreationRecord creation;
  final FieldMergeState type = FieldMergeState();
  final FieldMergeState content = FieldMergeState();
  final Map<String, FieldMergeState> props = {};

  /// Placement keeps the values of covered versions: the structural display
  /// fallbacks read a covered version's `parent`/`order` (the common base of
  /// competing heads, the pre-cycle base), and the payloads are tiny.
  final FieldMergeState placement = FieldMergeState(evictCoveredValues: false);

  /// The permanent deletion record; `null` while the block was never deleted.
  TombstoneRecord? tombstone;

  /// The current outcome of the deletion: `true` while retired. A keep-alive
  /// resolution sets this to `false` without discarding [tombstone].
  bool retired = false;

  /// `true` after a global identity collision: the ID is isolated from the
  /// normal tree and reads until explicit recovery.
  bool identityConflicted = false;

  BlockMergeState clone() {
    final copy = BlockMergeState(blockId: blockId, creation: creation)
      ..tombstone = tombstone
      ..retired = retired
      ..identityConflicted = identityConflicted;
    // The mutation stamps MUST survive the copy: MergeState's derived
    // placement-edge index compares them across an adopt to detect
    // edge-relevant changes, and a stamp reset here would look like a
    // placement mutation on every clone.
    copy.type.mutationVersion = type.mutationVersion;
    copy.type.headKeys.addAll(type.headKeys);
    copy.type.versions.addAll(type.versions);
    copy.type.historical.addAll(type.historical);
    copy.type.equivalence._parent.addAll(type.equivalence._parent);
    copy.content.mutationVersion = content.mutationVersion;
    copy.content.headKeys.addAll(content.headKeys);
    copy.content.versions.addAll(content.versions);
    copy.content.historical.addAll(content.historical);
    copy.content.equivalence._parent.addAll(content.equivalence._parent);
    copy.placement.mutationVersion = placement.mutationVersion;
    copy.placement.headKeys.addAll(placement.headKeys);
    copy.placement.versions.addAll(placement.versions);
    copy.placement.historical.addAll(placement.historical);
    copy.placement.equivalence._parent.addAll(placement.equivalence._parent);
    for (final entry in props.entries) {
      copy.props[entry.key] = entry.value.clone();
    }
    return copy;
  }

  bool get isRetired => retired;

  FieldMergeState prop(String key) => props.putIfAbsent(key, FieldMergeState.new);

  /// Versioned field states only (no placement), in deterministic order:
  /// `type`, `content`, then properties sorted by key, so derivation order
  /// never depends on map insertion order.
  Iterable<(String, FieldMergeState)> get versionedFields sync* {
    yield ('type', type);
    yield ('content', content);
    final keys = props.keys.toList()..sort();
    for (final key in keys) {
      yield ('props.$key', props[key]!);
    }
  }

  /// All versioned field states including placement, in deterministic order.
  Iterable<(String, FieldMergeState)> get allVersionedFields sync* {
    yield ('type', type);
    yield ('content', content);
    final keys = props.keys.toList()..sort();
    for (final key in keys) {
      yield ('props.$key', props[key]!);
    }
    yield ('placement', placement);
  }
}

/// The kind of a derived structural conflict (§7).
enum StructuralConflictKind { concurrentPlacement, cycle, deleteModify, deleteMove, newChildInDeletedSubtree }

/// A structural conflict derived from merge-state (§7). Candidates and their
/// common base are part of the derivation, so every reader reports the same
/// conflict and an explicit resolution can cover every resolved version.
final class StructuralConflict {
  StructuralConflict({required this.blockId, required this.kind, required List<String> versions, this.commonBaseKey, Map<String, Object?> detail = const {}})
    : versions = List.unmodifiable([...versions.toSet()]..sort()),
      detail = Map.unmodifiable(detail);

  final String blockId;
  final StructuralConflictKind kind;

  /// The involved version IDs (placement versions, delete versions, or
  /// retained field versions), sorted for a deterministic identity.
  final List<String> versions;

  /// The displayed base placement version when a unique common base exists
  /// (§7); `null` otherwise.
  final String? commonBaseKey;

  /// Deterministic extras (candidate placements, retained change JSON).
  final Map<String, Object?> detail;

  String get key => '$blockId|${kind.name}|${versions.join(',')}';

  Map<String, Object?> toJson() => {
    'block': blockId,
    'kind': kind.name,
    'versions': versions,
    if (commonBaseKey != null) 'commonBase': commonBaseKey,
    if (detail.isNotEmpty) 'detail': detail,
  };

  @override
  bool operator ==(Object other) => other is StructuralConflict && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

/// Different creation states for one block ID. The ID is isolated until
/// explicit recovery; no winner is chosen. [retained] stores version IDs and
/// bases, while values remain in the journal.
final class IdentityConflict {
  IdentityConflict({required this.blockId, required List<Map<String, Object?>> candidates, Map<String, Map<String, Map<String, Object?>>> retained = const {}})
    : candidates = List.unmodifiable(candidates),
      retained = {for (final entry in retained.entries) entry.key: Map.of(entry.value)};

  final String blockId;

  /// Every distinct creation state, sorted by canonical JSON.
  final List<Map<String, Object?>> candidates;

  /// Versions retained after the collision, keyed by field
  /// (`type`, `content`, `props.<key>`, `placement`, `@delete`,
  /// `creation`) and version ID; each entry carries the version's `base`
  /// (causal metadata). Values are not duplicated here — the journal is
  /// their authority (see the class doc).
  final Map<String, Map<String, Map<String, Object?>>> retained;

  String get key => blockId;

  IdentityConflict clone() => IdentityConflict(
    blockId: blockId,
    candidates: candidates.map(Map.of).toList(),
    retained: {
      for (final entry in retained.entries) entry.key: {for (final inner in entry.value.entries) inner.key: Map.of(inner.value)},
    },
  );

  Map<String, Object?> toJson() => {
    'block': blockId,
    'candidates': candidates,
    if (retained.isNotEmpty)
      'retained': {
        for (final field in (retained.keys.toList()..sort())) field: {for (final key in (retained[field]!.keys.toList()..sort())) key: retained[field]![key]},
      },
  };
}

/// A field conflict view derived from merge-state: the competing versions of
/// one field with their values and the versions they were based on (§5).
final class FieldConflict {
  FieldConflict({required this.blockId, required this.field, required List<FieldVersionRecord> versions})
    : versions = List.unmodifiable(versions),
      base = List.unmodifiable(_commonBase(versions));

  final String blockId;
  final String field;
  final List<FieldVersionRecord> versions;

  /// The common base versions shared by the competing versions (§5).
  final List<ValueVersionId> base;

  static List<ValueVersionId> _commonBase(List<FieldVersionRecord> versions) {
    if (versions.isEmpty) return const [];
    final common = {for (final b in versions.first.base) b.canonical: b};
    for (final version in versions.skip(1)) {
      common.removeWhere((key, _) => !version.base.any((b) => b.canonical == key));
    }
    final result = common.values.toList()..sort();
    return result;
  }
}

/// The full deterministic merge-state (§1, §11).
final class MergeState {
  MergeState({BlockSchemaRegistry? schemas}) : schemas = schemas ?? BlockSchemaRegistry.standard();

  final Map<String, BlockMergeState> blocks = {};

  /// The compact applied-transaction records (causal metadata, never the
  /// full transactions or their changes): the journal is the full history.
  final Map<String, AppliedTransactionSummary> transactions = {};

  /// Reported global identity collisions: the ID is isolated, every creation
  /// state is retained for explicit recovery (§4).
  final Map<String, IdentityConflict> identityConflicts = {};

  /// The schema set under which this state merges (§6). Sync rules are
  /// vault-wide: a state built under different merge rules is a defect, not
  /// a mergeable difference.
  BlockSchemaRegistry schemas;

  // -------------------------------------------------- derived in-memory index
  // Two derived, IN-MEMORY-ONLY indexes keep repeated reads off the full
  // history. They are never a second source of truth: both rebuild from the
  // same maps they index, and both are invalidated on EVERY mutation.

  /// O(1) per-stream head (the maximum applied seq), maintained on
  /// application and on cache restore. Write the transactions map ONLY
  /// through [recordAppliedTransaction] so this lookup can never diverge
  /// from the map it summarizes.
  final Map<String, int> _streamHeads = {};

  /// The highest applied sequence of [streamCanonical], or 0 when the stream
  /// has no applied transactions here.
  int appliedStreamHead(String streamCanonical) => _streamHeads[streamCanonical] ?? 0;

  Map<String, int> get streamHeads => Map.unmodifiable(_streamHeads);

  /// Records one applied summary in [transactions] and advances the head
  /// index — the single write path both the engine and the cache restore use.
  void recordAppliedTransaction(AppliedTransactionSummary tx) {
    transactions[tx.txId.canonical] = tx;
    final key = tx.streamId.canonical;
    if (tx.seq > (_streamHeads[key] ?? 0)) {
      _streamHeads[key] = tx.seq;
    }
  }

  /// Restores a verified stream frontier without restoring the journal itself.
  void restoreStreamHead(StreamId stream, int seq) {
    final key = stream.canonical;
    if (seq > (_streamHeads[key] ?? 0)) {
      _streamHeads[key] = seq;
    }
  }

  /// Adopts a fully hydrated staging state (from [clone]) in one step so a
  /// failed causal-history resolution never leaves partial blocks or
  /// transaction summaries in the live state.
  void adoptHydrated(MergeState hydrated) {
    blocks
      ..clear()
      ..addAll(hydrated.blocks);
    transactions
      ..clear()
      ..addAll(hydrated.transactions);
    _streamHeads
      ..clear()
      ..addAll(hydrated._streamHeads);
    identityConflicts
      ..clear()
      ..addAll(hydrated.identityConflicts);
    invalidateDerivedCaches();
  }

  /// Cached placement-edge index for the structural derivation (cycle and
  /// conflict detection). Rebuilt lazily, invalidated by [invalidateDerivedCaches]
  /// on every block mutation ([TxWorkspace.adopt] and cache restore) — a
  /// placement/identity/delete change must never be answered from a stale
  /// index, and `displayedParent`/`displayedPlacement` read the live field
  /// states directly, never this cache.
  List<({String from, String to, String versionKey})>? _placementEdgesCache;

  /// Verification counter (in-memory only): how many times the edge index
  /// was actually rebuilt. Tests pin hot paths to a bounded number of
  /// rebuilds instead of relying on wall time.
  int debugPlacementEdgeRebuildCount = 0;

  /// Invalidates every derived index after a mutation. Called by
  /// [TxWorkspace.adopt] and by cache restore — never from a read path.
  void invalidateDerivedCaches() {
    _placementEdgesCache = null;
  }

  // ------------------------------------------------------------ transaction

  /// `true` when [txId] is an ancestor-or-self of [descendantTxId] in the
  /// applied transaction DAG.
  bool isAncestorTransaction(TransactionId txId, TransactionId descendantTxId) => _isAncestorTx(txId.canonical, descendantTxId.canonical, <String>{});

  bool _isAncestorTx(String txKey, String descendantKey, Set<String> visited) {
    final ancestorId = TransactionId.parse(txKey);
    final descendantId = TransactionId.parse(descendantKey);
    if (ancestorId.streamId == descendantId.streamId) {
      return ancestorId.seq <= descendantId.seq;
    }
    // Iterative for the same reason as FieldMergeState._isAncestor: deep
    // transaction chains must not overflow the stack, and the visited guard
    // keeps a corrupted parent cycle from hanging the walk.
    final pending = <String>[descendantKey];
    while (pending.isNotEmpty) {
      final key = pending.removeLast();
      if (!visited.add(key)) continue;
      if (txKey == key) return true;
      final tx = transactions[key];
      if (tx == null) continue;
      pending.addAll([for (final parent in tx.parents) parent.canonical]);
    }
    return false;
  }

  BlockMergeState block(String blockId) => blocks[blockId]!;

  /// A deep copy used for atomic application: the engine plans and applies a
  /// transaction on the clone and adopts it into the live state only on
  /// success, so a failure can never leave partially applied changes.
  MergeState clone() {
    final copy = MergeState(schemas: schemas);
    for (final entry in blocks.entries) {
      copy.blocks[entry.key] = entry.value.clone();
    }
    copy.transactions.addAll(transactions);
    copy._streamHeads.addAll(_streamHeads);
    for (final entry in identityConflicts.entries) {
      copy.identityConflicts[entry.key] = entry.value.clone();
    }
    return copy;
  }

  /// Every live value conflict, in deterministic order (§5). Identity-
  /// conflicted blocks are isolated and excluded.
  List<FieldConflict> get fieldConflicts {
    final result = <FieldConflict>[];
    final blockIds = blocks.keys.toList()..sort();
    for (final blockId in blockIds) {
      final block = blocks[blockId]!;
      if (block.identityConflicted) {
        continue;
      }
      for (final (field, fieldState) in block.versionedFields) {
        if (fieldState.headKeys.length > 1) {
          result.add(FieldConflict(blockId: blockId, field: field, versions: [for (final headKey in fieldState.headKeys) fieldState.versions[headKey]!]));
        }
      }
    }
    return result;
  }

  // ------------------------------------------------------- structural reads

  /// Single placement head, or the common base during placement conflicts and
  /// cycles. Retired and identity-conflicted blocks have no displayed parent.
  String? displayedParent(String blockId) {
    final block = blocks[blockId];
    if (block == null || block.identityConflicted || block.retired) {
      return null;
    }
    final placement = block.placement;
    final participating = _cycleParticipatingVersions(block);
    if (participating.isNotEmpty) {
      final baseKey = _maximalCommonAncestor(placement, participating);
      if (baseKey != null) {
        return _placementValue(placement.versions[baseKey]!).parent;
      }
      return null;
    }
    if (placement.headKeys.length == 1) {
      return _placementValue(placement.versions[placement.headKeys.first]!).parent;
    }
    final baseKey = _placementCommonBase(block);
    if (baseKey != null) {
      return _placementValue(placement.versions[baseKey]!).parent;
    }
    return null;
  }

  /// The displayed placement (order key and version) used for sibling
  /// ordering, with the same fallbacks as [displayedParent].
  ({String order, ValueVersionId version})? displayedPlacement(String blockId) {
    final block = blocks[blockId];
    if (block == null || block.identityConflicted || block.retired) {
      return null;
    }
    final placement = block.placement;
    final participating = _cycleParticipatingVersions(block);
    String? baseKey;
    if (participating.isNotEmpty) {
      baseKey = _maximalCommonAncestor(placement, participating);
      if (baseKey == null) {
        return null;
      }
    } else if (placement.headKeys.length == 1) {
      baseKey = placement.headKeys.first;
    } else {
      baseKey = _placementCommonBase(block);
      if (baseKey == null) {
        return null;
      }
    }
    final record = placement.versions[baseKey]!;
    return (order: _placementValue(record).order, version: record.version);
  }

  ({String? parent, String order}) _placementValue(FieldVersionRecord record) {
    final value = record.value as Map<String, Object?>;
    return (parent: value['parent'] as String?, order: value['order'] as String);
  }

  /// The unique common base of the block's competing placement heads, if any
  /// (§7).
  String? _placementCommonBase(BlockMergeState block) {
    if (block.placement.headKeys.length <= 1) {
      return null;
    }
    final candidates = [...block.placement.headKeys]..sort();
    return _maximalCommonAncestor(block.placement, candidates);
  }

  /// The maximal version that is a causal ancestor of every key in [keys]
  /// and is not itself one of them (§7).
  String? _maximalCommonAncestor(FieldMergeState placement, Iterable<String> keys) {
    final keySet = keys.toSet();
    final common = <String>[];
    for (final entry in placement.versions.entries) {
      final key = entry.key;
      if (keySet.contains(key)) continue;
      if (keySet.every((candidate) => placement.isAncestorKey(key, candidate))) {
        common.add(key);
      }
    }
    if (common.isEmpty) return null;
    common.sort();
    for (final key in common.reversed) {
      if (common.every((other) => other == key || placement.isAncestorKey(other, key))) {
        return key;
      }
    }
    return common.last;
  }

  // ------------------------------------------------------------ cycle graph

  /// Eagerly initializes the placement-edge index after a mutation, so an
  /// edge-relevant apply rebuilds it now (in the mutation window), not on the
  /// next read. No-op when the cache is still valid.
  void ensurePlacementEdges() {
    _placementEdges();
  }

  List<({String from, String to, String versionKey})> _placementEdges() {
    final cached = _placementEdgesCache;
    if (cached != null) {
      return cached;
    }
    debugPlacementEdgeRebuildCount++;
    final edges = <({String from, String to, String versionKey})>[];
    for (final entry in blocks.entries) {
      final block = entry.value;
      if (block.identityConflicted) {
        continue;
      }
      for (final versionEntry in block.placement.versions.entries) {
        final key = versionEntry.key;
        final isHead = block.placement.headKeys.contains(key);
        final coveredByOtherHead = block.placement.headKeys.where((head) => head != key).any((head) => block.placement.isAncestorKey(key, head));
        if (!isHead && coveredByOtherHead) {
          continue;
        }
        final parent = _placementValue(versionEntry.value).parent;
        if (parent != null && blocks.containsKey(parent) && !blocks[parent]!.identityConflicted) {
          edges.add((from: entry.key, to: parent, versionKey: key));
        }
      }
    }
    _placementEdgesCache = edges;
    return edges;
  }

  bool _reaches(String from, String target, List<({String from, String to, String versionKey})> edges, Set<String> visited) {
    if (!visited.add(from)) return false;
    if (from == target) return true;
    for (final edge in edges) {
      if (edge.from == from && _reaches(edge.to, target, edges, visited)) {
        return true;
      }
    }
    return false;
  }

  /// The placement versions of [block] whose edge lies on a directed cycle,
  /// as a pure function of merge-state (§7).
  Set<String> _cycleParticipatingVersions(BlockMergeState block) {
    final edges = _placementEdges();
    final participating = <String>{};
    for (final entry in block.placement.versions.entries) {
      final key = entry.key;
      final isHead = block.placement.headKeys.contains(key);
      final coveredByOtherHead = block.placement.headKeys.where((head) => head != key).any((head) => block.placement.isAncestorKey(key, head));
      if (!isHead && coveredByOtherHead) {
        continue;
      }
      final parent = _placementValue(entry.value).parent;
      if (parent != null && blocks.containsKey(parent) && _reaches(parent, block.blockId, edges, <String>{})) {
        participating.add(key);
      }
    }
    return participating;
  }

  // ------------------------------------------------------------ derivation

  /// Derives delete/modify, delete/move, new-child-in-deleted-subtree,
  /// concurrent-placement and cycle conflicts. Every competing delete is
  /// included; a resolution must acknowledge all of them.
  List<StructuralConflict> deriveStructuralConflicts() {
    final conflicts = <StructuralConflict>[];
    final blockIds = blocks.keys.toList()..sort();
    for (final blockId in blockIds) {
      final block = blocks[blockId]!;
      if (block.identityConflicted) {
        continue;
      }
      final tombstone = block.tombstone;
      if (tombstone != null && block.retired) {
        final deleteVersionKeys = [for (final d in tombstone.deleteVersions) d.canonical]..sort();
        final acknowledgedDeletes = tombstone.deleteVersions.where((d) => tombstone.base.any((b) => b.canonical == d.canonical)).toList();
        final unacknowledgedDeletes = tombstone.deleteVersions.where((d) => !tombstone.base.any((b) => b.canonical == d.canonical)).toList();
        // The retirement is contested when a resolution has acknowledged some
        // competing deletes but not every one of them: a delete concurrent
        // with a keep-alive resolution must not silently win or vanish (§7).
        final contested = acknowledgedDeletes.isNotEmpty && unacknowledgedDeletes.isNotEmpty;

        bool isUncovered(FieldMergeState fieldState, String headKey) {
          if (fieldState.headCoveredBy(headKey, tombstone.base)) return false;
          final headTx = fieldState.versions[headKey]!.version.transactionId;
          // Work in the causal future of an acknowledged delete (e.g. the
          // placement a keep-alive resolution wrote) responded to the
          // retirement; it is not competing work a deleter missed.
          if (acknowledgedDeletes.any((d) => isAncestorTransaction(d.transactionId, headTx))) {
            return false;
          }
          // A version is concurrent with the retirement only when EVERY
          // competing deleter could not have known it.
          return tombstone.deleteVersions.every((d) => !isAncestorTransaction(headTx, d.transactionId));
        }

        final uncoveredFields = <String>[];
        for (final (_, fieldState) in block.versionedFields) {
          for (final headKey in fieldState.headKeys) {
            if (isUncovered(fieldState, headKey)) {
              uncoveredFields.add(headKey);
            }
          }
        }
        if (uncoveredFields.isNotEmpty || contested) {
          // Every competing delete version is listed, so an explicit
          // resolution MUST cover each one it keeps alive.
          conflicts.add(StructuralConflict(blockId: blockId, kind: StructuralConflictKind.deleteModify, versions: [...deleteVersionKeys, ...uncoveredFields]));
        }
        final uncoveredPlacements = <String>[];
        for (final headKey in block.placement.headKeys) {
          if (isUncovered(block.placement, headKey)) {
            uncoveredPlacements.add(headKey);
          }
        }
        if (uncoveredPlacements.isNotEmpty) {
          conflicts.add(StructuralConflict(blockId: blockId, kind: StructuralConflictKind.deleteMove, versions: [...deleteVersionKeys, ...uncoveredPlacements]));
        }
        continue;
      }

      // Live (or restored) block displayed under a retired parent.
      final parent = displayedParent(blockId);
      if (parent != null && blocks[parent]?.retired == true) {
        final retireTombstone = blocks[parent]!.tombstone!;
        final parentDeleteKeys = [for (final d in retireTombstone.deleteVersions) d.canonical]..sort();
        // The child predates the retirement when it was created before ANY
        // of the competing deletes.
        final predatesRetirement = retireTombstone.deleteVersions.any((d) => isAncestorTransaction(block.creation.createVersion.transactionId, d.transactionId));
        if (predatesRetirement) {
          if (block.placement.headKeys.isNotEmpty) {
            conflicts.add(
              StructuralConflict(
                blockId: blockId,
                kind: StructuralConflictKind.deleteMove,
                versions: [...parentDeleteKeys, ...block.placement.headKeys],
                detail: {'parent': parent},
              ),
            );
          }
        } else {
          conflicts.add(
            StructuralConflict(
              blockId: blockId,
              kind: StructuralConflictKind.newChildInDeletedSubtree,
              versions: [...parentDeleteKeys, block.creation.createVersion.canonical],
              detail: {'parent': parent},
            ),
          );
        }
      }

      // Concurrent placements: several competing heads (cycles are reported
      // separately, per participating version).
      final participating = _cycleParticipatingVersions(block);
      if (block.placement.headKeys.length > 1 && participating.isEmpty) {
        final candidates = [...block.placement.headKeys]..sort();
        conflicts.add(
          StructuralConflict(
            blockId: blockId,
            kind: StructuralConflictKind.concurrentPlacement,
            versions: candidates,
            commonBaseKey: _placementCommonBase(block),
            detail: {
              'candidates': {for (final key in candidates) key: block.placement.versions[key]!.value},
            },
          ),
        );
      }
    }

    // Cycle conflicts: one per participating placement version, identical on
    // every reader (§7).
    final edges = _placementEdges();
    for (final edge in edges) {
      if (_reaches(edge.to, edge.from, edges, <String>{})) {
        conflicts.add(
          StructuralConflict(
            blockId: edge.from,
            kind: StructuralConflictKind.cycle,
            versions: [edge.versionKey],
            detail: {'placement': blocks[edge.from]!.placement.versions[edge.versionKey]!.value},
          ),
        );
      }
    }
    conflicts.sort((a, b) => a.key.compareTo(b.key));
    return conflicts;
  }

  // -------------------------------------------------------------- snapshot

  /// Encodes a stored value for snapshots: the deleted-property marker
  /// becomes a structural flag so snapshots stay unambiguous JSON.
  static Object? encodeStoredValue(Object? value) => identical(value, propDeleted) ? const {'deleted': true} : value;

  /// The schema set in deterministic form: every property schema with its
  /// full semantics (policy, version, reference flag) and every conversion
  /// mapping with its named semantics. Readers with different merge rules
  /// never produce the same state hash by accident (§6, §11).
  Map<String, Object?> schemasSnapshot() => {
    'properties': {
      for (final schema in ([...schemas.properties]..sort((a, b) => a.key.compareTo(b.key))))
        'props.${schema.key}': {'policy': schema.policy.wireName, 'schemaVersion': schema.schemaVersion, 'reference': schema.reference},
    },
    'conversions': [
      for (final mapping in schemas.conversions) {'from': mapping.from, 'to': mapping.to, 'mappingVersion': mapping.mappingVersion, 'semantics': mapping.semantics.name},
    ],
  };

  /// Canonical snapshot for convergence checks. Includes merge-relevant state
  /// and schema, excludes arrival-order artifacts, and marks evicted values
  /// explicitly instead of substituting placeholders.
  Map<String, Object?> canonicalSnapshot({bool includeCoveredMetadata = true}) {
    final blockIds = blocks.keys.toList()..sort();
    final derivedConflicts = deriveStructuralConflicts();
    return {
      'schemas': schemasSnapshot(),
      'blocks': [for (final blockId in blockIds) _blockSnapshot(blocks[blockId]!, includeCoveredMetadata: includeCoveredMetadata)],
      'structuralConflicts': [for (final conflict in derivedConflicts) conflict.toJson()],
      'identityConflicts': [for (final key in (identityConflicts.keys.toList()..sort())) identityConflicts[key]!.toJson()],
    };
  }

  Map<String, Object?> _fieldStateSnapshot(FieldMergeState fieldState, {bool includeCoveredMetadata = true}) => {
    'heads': [...fieldState.headKeys]..sort(),
    'versions': {
      for (final key in (fieldState.versions.keys.toList()..sort()))
        key: {
          'value': encodeStoredValue(fieldState.versions[key]!.value),
          'base': [for (final b in fieldState.versions[key]!.base) b.canonical],
        },
    },
    if (includeCoveredMetadata && fieldState.historical.isNotEmpty)
      'historical': {
        for (final key in (fieldState.historical.keys.toList()..sort()))
          key: {
            'evicted': true,
            'base': [for (final b in fieldState.historical[key]!.base) b.canonical],
            'policy': fieldState.historical[key]!.policy.wireName,
          },
      },
    'equivalence': fieldState.equivalence.toJson(),
  };

  Map<String, Object?> _blockSnapshot(BlockMergeState block, {bool includeCoveredMetadata = true}) {
    final tombstone = block.tombstone;
    return {
      'block': block.blockId,
      'createVersion': block.creation.createVersion.canonical,
      if (!block.identityConflicted) 'creation': block.creation.state,
      'type': _fieldStateSnapshot(block.type, includeCoveredMetadata: includeCoveredMetadata),
      'content': _fieldStateSnapshot(block.content, includeCoveredMetadata: includeCoveredMetadata),
      'props': {for (final key in (block.props.keys.toList()..sort())) key: _fieldStateSnapshot(block.props[key]!, includeCoveredMetadata: includeCoveredMetadata)},
      'placement': _fieldStateSnapshot(block.placement, includeCoveredMetadata: includeCoveredMetadata),
      if (tombstone != null)
        'tombstone': {
          'deleteVersion': tombstone.deleteVersion.canonical,
          'deleteVersions': [for (final d in tombstone.deleteVersions) d.canonical],
          'base': [for (final b in tombstone.base) b.canonical],
          'retired': block.retired,
        },
    };
  }
}

/// Copy-on-write workspace for one atomic transaction. Only touched blocks and
/// conflicts are cloned; failures discard the workspace.
final class TxWorkspace {
  final Map<String, BlockMergeState> blocks = {};
  final Map<String, IdentityConflict> identityConflicts = {};

  /// The mutable copy of [blockId], cloned from the live state on first
  /// access. The block must exist in the live state.
  BlockMergeState block(MergeState state, String blockId) => blocks.putIfAbsent(blockId, () => state.blocks[blockId]!.clone());

  /// Registers a freshly materialized block (no live-state clone needed).
  void insertBlock(BlockMergeState block) {
    blocks[block.blockId] = block;
  }

  /// The mutable copy of the identity conflict for [blockId].
  IdentityConflict conflict(MergeState state, String blockId) => identityConflicts.putIfAbsent(blockId, () => state.identityConflicts[blockId]!.clone());

  /// Adopts touched entries and invalidates the placement-edge cache only for
  /// structural, deletion or identity changes. Untouched instances are shared.
  void adopt(MergeState state) {
    var edgesDirty = false;
    for (final entry in blocks.entries) {
      final previous = state.blocks[entry.key];
      if (previous == null ||
          previous.retired != entry.value.retired ||
          previous.identityConflicted != entry.value.identityConflicted ||
          !identical(previous.tombstone, entry.value.tombstone) ||
          previous.placement.mutationVersion != entry.value.placement.mutationVersion) {
        edgesDirty = true;
      }
      state.blocks[entry.key] = entry.value;
    }
    if (identityConflicts.isNotEmpty) {
      edgesDirty = true;
    }
    for (final entry in identityConflicts.entries) {
      state.identityConflicts[entry.key] = entry.value;
    }
    if (edgesDirty) {
      state.invalidateDerivedCaches();
    }
  }
}
