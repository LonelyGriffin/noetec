// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Save-transaction construction for sync v3: changed-field extraction
// relative to the editor/save base (docs/contracts/sync-transactions-v3.md §5,
// STORAGE_REDESIGN_PLAN.md §7), so only fields that actually changed receive
// new versions; the unsaved editing branch that stays attached to its
// original base without rebasing on remote updates (02-page-editing-and-saving.spec
// "Unsaved editing base"); property presence (absent vs. present `null` vs.
// deletion, §6); and copy ID assignment with typed-reference remapping
// (§4) — arbitrary user strings are never interpreted as references.

import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/json_values.dart';
import 'package:noetec/systems/sync_v3_system/block_schema_registry.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

/// The save base of one block: the saved values the editor started from and
/// the value version IDs attached to them. Property presence is keyed:
/// a key in [props] is present (its value may be `null` = cleared); an
/// absent key is absent — distinct states (§6).
final class BlockSaveBase {
  BlockSaveBase({
    required this.blockId,
    required this.type,
    this.content,
    this.props = const {},
    this.parentId,
    required this.orderKey,
    Map<String, List<ValueVersionId>>? fieldBaseVersions,
  }) : fieldBaseVersions = fieldBaseVersions ?? const {};

  final String blockId;
  final String type;
  final Object? content;
  final Map<String, Object?> props;

  /// Structural placement at the base.
  final String? parentId;
  final String orderKey;

  /// The saved value versions per field (`type`, `content`, `props.<key>`,
  /// `placement`). A save from this base bases its changed fields on exactly
  /// these versions, even after remote updates (§5).
  final Map<String, List<ValueVersionId>> fieldBaseVersions;

  List<ValueVersionId> baseFor(String field) => fieldBaseVersions[field] ?? const [];

  /// Captures the current saved state of [blockId] as an editor save base.
  /// Editing must start from resolved state: a field with several competing
  /// versions or a placement without a displayed state raises [StateError]
  /// and requires an explicit resolution first (§5.1, §7).
  factory BlockSaveBase.captureFrom(MergeState state, String blockId) {
    final block = state.blocks[blockId];
    if (block == null) {
      throw ArgumentError.value(blockId, 'blockId', 'unknown block');
    }
    if (block.identityConflicted) {
      throw StateError('block $blockId has an unresolved identity conflict; recover it before editing');
    }
    List<ValueVersionId> versionsOf(ValueMergeState family, String field) {
      if (family.headKeys.length > 1) {
        throw StateError('field $field of $blockId has an unresolved conflict; resolve it before editing');
      }
      return [for (final headKey in family.headKeys) family.versions[headKey]!.version];
    }

    final fieldBaseVersions = <String, List<ValueVersionId>>{
      'type': versionsOf(block.type, 'type'),
      'content': versionsOf(block.content, 'content'),
      'placement': versionsOf(block.placement, 'placement'),
    };
    for (final entry in block.props.entries) {
      fieldBaseVersions['props.${entry.key}'] = versionsOf(entry.value, 'props.${entry.key}');
    }

    Object? valueOf(ValueMergeState family) => family.headKeys.isEmpty ? null : family.versions[family.headKeys.first]!.value;
    if (block.placement.headKeys.isNotEmpty && state.displayedPlacement(blockId) == null) {
      throw StateError('placement of $blockId has no displayed state; resolve the structural conflict before editing');
    }
    final parent = state.displayedParent(blockId);
    if (parent != null && state.blocks[parent]?.retired == true) {
      throw StateError('block $blockId is inside a deleted subtree; resolve the structural conflict before editing');
    }
    // A deleted property enters the editor base as ABSENT: it is omitted from
    // [props] (the propDeleted marker never leaks into editor state), while
    // its deletion version stays in [fieldBaseVersions] so a later delete is
    // a no-op and a later re-creation bases on the deletion.
    final props = <String, Object?>{};
    for (final entry in block.props.entries) {
      final value = valueOf(entry.value);
      if (identical(value, propDeleted)) {
        continue;
      }
      props[entry.key] = value;
    }
    return BlockSaveBase(
      blockId: blockId,
      type: (valueOf(block.type) ?? '') as String,
      content: valueOf(block.content),
      props: props,
      parentId: parent,
      orderKey: state.displayedPlacement(blockId)?.order ?? 'n',
      fieldBaseVersions: fieldBaseVersions,
    );
  }
}

/// The current editor state of one block to save.
final class BlockSaveState {
  BlockSaveState({required this.blockId, required this.type, this.content, this.props = const {}, this.deletedProps = const {}, this.parentId, required this.orderKey});

  /// Builds the save state from a shared-schema block plus its structural
  /// placement. The content is the shared inline shape so the sync payload
  /// and the page v4 projection carry the same values.
  factory BlockSaveState.fromBlock(PageBlock block, {required String? parentId, required String orderKey, Set<String> deletedProps = const {}}) {
    return BlockSaveState(
      blockId: block.id,
      type: block.type,
      content: block.segments == null
          ? null
          : [
              for (final segment in block.segments!) {'type': segment.type, ...segment.fields},
            ],
      props: block.props ?? const {},
      deletedProps: deletedProps,
      parentId: parentId,
      orderKey: orderKey,
    );
  }

  final String blockId;
  final String type;
  final Object? content;
  final Map<String, Object?> props;

  /// Properties explicitly deleted by the editor (absent is not a deletion).
  final Set<String> deletedProps;
  final String? parentId;
  final String orderKey;
}

/// An explicit deletion the editor wants to save: one block, retired
/// independently of every other block (§4). [base] carries the value
/// versions the deleter saw.
final class DeleteIntent {
  const DeleteIntent({required this.blockId, this.base = const []});

  final String blockId;
  final List<ValueVersionId> base;
}

/// Builds the change list of one save transaction from a save base and the
/// current editor state. The writer owns the transaction metadata (stream,
/// sequence, HLC, parents); the builder assigns change indexes in list order.
final class SaveTransactionBuilder {
  SaveTransactionBuilder({BlockSchemaRegistry? schemas}) : schemas = schemas ?? BlockSchemaRegistry.standard();

  final BlockSchemaRegistry schemas;

  /// Extracts the changes of one logical save. Only fields whose value
  /// actually differs from [base] receive a change and a new version (§5);
  /// unchanged fields never overwrite remote values. Blocks in
  /// [createdBlockIds] (or absent from [base]) become creations; their IDs
  /// are part of the editor action data so WAL replay is deterministic.
  /// Property deletions are explicit through [BlockSaveState.deletedProps]:
  /// absent, present `null`, and deleted stay distinct (§6).
  List<TxChange> buildChanges({
    required TransactionId txId,
    required List<BlockSaveBase> base,
    required List<BlockSaveState> current,
    Set<String> createdBlockIds = const {},
    List<DeleteIntent> deletes = const [],
  }) {
    final baseById = {for (final entry in base) entry.blockId: entry};
    final changes = <TxChange>[];
    ValueVersionId version() => ValueVersionId(txId, changes.length);

    final orderedCurrent = [...current]..sort((a, b) => a.blockId.compareTo(b.blockId));
    for (final block in orderedCurrent) {
      final baseEntry = baseById[block.blockId];
      if (baseEntry == null || createdBlockIds.contains(block.blockId)) {
        changes.add(
          CreateBlockChange(
            blockId: block.blockId,
            type: block.type,
            parentId: block.parentId,
            orderKey: block.orderKey,
            props: block.props.isEmpty ? null : Map.of(block.props),
            content: block.content == null ? null : _deepJson(block.content) as List<Object?>,
          ),
        );
        continue;
      }
      final overlap = block.deletedProps.where(block.props.containsKey).toList();
      if (overlap.isNotEmpty) {
        throw ArgumentError.value(block.deletedProps, 'deletedProps', 'properties listed as both present and deleted: $overlap');
      }
      if (baseEntry.type != block.type) {
        changes.add(
          FieldValueChange(
            blockId: block.blockId,
            field: 'type',
            base: baseEntry.baseFor('type'),
            version: version(),
            value: block.type,
            policy: schemas.policyFor('type').wireName,
          ),
        );
      }
      if (!jsonDeepEquals(baseEntry.content, block.content)) {
        changes.add(
          FieldValueChange(
            blockId: block.blockId,
            field: 'content',
            base: baseEntry.baseFor('content'),
            version: version(),
            value: block.content == null ? null : _deepJson(block.content),
            policy: schemas.policyFor('content').wireName,
          ),
        );
      }
      final propKeys = <String>{...baseEntry.props.keys, ...block.props.keys, ...block.deletedProps}.toList()..sort();
      for (final key in propKeys) {
        final field = 'props.$key';
        final basePresent = baseEntry.props.containsKey(key);
        final baseValue = baseEntry.props[key];
        if (block.deletedProps.contains(key)) {
          if (basePresent) {
            changes.add(DeletePropertyChange(blockId: block.blockId, key: key, base: baseEntry.baseFor(field), version: version()));
          }
          continue;
        }
        final currentPresent = block.props.containsKey(key);
        final currentValue = block.props[key];
        if (!currentPresent) {
          continue; // stays absent; only an explicit deletion removes a property
        }
        if (!basePresent || !jsonDeepEquals(baseValue, currentValue)) {
          changes.add(
            FieldValueChange(
              blockId: block.blockId,
              field: field,
              base: baseEntry.baseFor(field),
              version: version(),
              value: _deepJson(currentValue),
              policy: schemas.policyFor(field).wireName,
            ),
          );
        }
      }
      if (baseEntry.parentId != block.parentId || baseEntry.orderKey != block.orderKey) {
        changes.add(PlacementChange(blockId: block.blockId, parentId: block.parentId, orderKey: block.orderKey, base: baseEntry.baseFor('placement'), version: version()));
      }
    }

    final orderedDeletes = [...deletes]..sort((a, b) => a.blockId.compareTo(b.blockId));
    for (final delete in orderedDeletes) {
      changes.add(DeleteBlocksChange(blockId: delete.blockId, base: delete.base, version: version()));
    }
    return changes;
  }

  /// Copies JSON-shaped values so saved changes never alias editor state.
  Object? _deepJson(Object? value) => switch (value) {
    Map<String, Object?>() => {for (final entry in value.entries) entry.key: _deepJson(entry.value)},
    List<Object?>() => [for (final element in value) _deepJson(element)],
    _ => value,
  };
}

/// The unsaved editing branch: the saved base captured when editing started
/// plus the current editor state and every ID the editor actions created.
/// Incoming saved changes never rebase this branch; a save builds its
/// transaction from the original base versions, so independent fields merge,
/// equal concurrent values become equivalent, and differing values conflict
/// (02-page-editing-and-saving.spec "Unsaved editing base").
final class UnsavedEditorBranch {
  UnsavedEditorBranch({required this.base, SaveTransactionBuilder? builder}) : builder = builder ?? SaveTransactionBuilder();

  final SaveTransactionBuilder builder;

  /// The save base captured when editing started; never rebased.
  final List<BlockSaveBase> base;

  /// The current editor state above the base.
  final List<BlockSaveState> current = [];

  /// Every block ID created by editor actions, kept in the branch data so
  /// WAL replay produces the same identities as the original session.
  final Set<String> createdBlockIds = {};

  /// Explicit deletions staged by the editor.
  final List<DeleteIntent> deletes = [];

  void upsert(BlockSaveState state) {
    current.removeWhere((entry) => entry.blockId == state.blockId);
    current.add(state);
  }

  void stageDelete(DeleteIntent intent) {
    deletes.removeWhere((entry) => entry.blockId == intent.blockId);
    deletes.add(intent);
  }

  /// Builds the save transaction's changes from the original base.
  List<TxChange> save({required TransactionId txId}) {
    return builder.buildChanges(txId: txId, base: base, current: current, createdBlockIds: createdBlockIds, deletes: deletes);
  }
}

/// Copy ID assignment for blocks and subtrees (§4,
/// 02-page-editing-and-saving.spec "Copy"). Every copied block receives a
/// fresh ID; typed references inside the copied set — `ref` inline targets
/// and properties whose schema declares them as references — point at the
/// copies; arbitrary string values, references outside the copy, and incoming
/// references stay unchanged.
abstract final class CopyIdAssignment {
  static CopyResult remap({required List<BlockSaveState> blocks, required String Function() newId, BlockSchemaRegistry? schemas}) {
    final copiedIds = {for (final block in blocks) block.blockId};
    final idMap = {for (final block in blocks) block.blockId: newId()};
    final schemaSet = schemas ?? BlockSchemaRegistry.standard();
    final copied = [
      for (final block in blocks)
        BlockSaveState(
          blockId: idMap[block.blockId]!,
          type: block.type,
          content: _remapContent(block.content, idMap, copiedIds),
          props: {
            for (final entry in block.props.entries)
              entry.key: schemaSet.isReferenceProperty(entry.key) && entry.value is String && copiedIds.contains(entry.value) ? idMap[entry.value] : entry.value,
          },
          deletedProps: block.deletedProps,
          parentId: block.parentId != null && copiedIds.contains(block.parentId) ? idMap[block.parentId] : block.parentId,
          orderKey: block.orderKey,
        ),
    ];
    return CopyResult(idMap: idMap, blocks: copied);
  }

  static Object? _remapContent(Object? content, Map<String, String> idMap, Set<String> copiedIds) {
    if (content is! List<Object?>) {
      return content;
    }
    return [
      for (final inline in content)
        if (inline is Map<String, Object?>) _remapInline(inline, idMap, copiedIds) else inline,
    ];
  }

  static Map<String, Object?> _remapInline(Map<String, Object?> inline, Map<String, String> idMap, Set<String> copiedIds) {
    final target = inline['target'];
    if (inline['type'] == 'ref' && target is String && copiedIds.contains(target)) {
      return {...inline, 'target': idMap[target]};
    }
    return inline;
  }
}

final class CopyResult {
  const CopyResult({required this.idMap, required this.blocks});

  /// Fresh ID per copied block ID.
  final Map<String, String> idMap;

  /// The copied blocks with fresh IDs and remapped internal references.
  final List<BlockSaveState> blocks;
}
