// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Merge-state → index snapshot (decisions-rationale.md §Local writer state and rebuildable index). A pure, synchronous
// projection of one merge-state into the replaceable rows of
// `.noetec/cache/index.sqlite`: the LIVE DISPLAYED block state (never a
// materialization of query results into the tree), stable IDs, structural
// parent and owning page, typed properties with head-version provenance,
// typed references (occurrences, not second parents), permanent tombstones,
// conflicts, blob references with local availability, and view-scoped
// placements.
//
// The indexer is deterministic: it reads only merge-state (order-independent
// by contract), so any two devices with the same verified transaction set
// build identical index content.
//
// Per-block extraction (indexBlock) backs the INCREMENTAL apply path: a
// transaction set re-derives exactly the rows of the blocks it touched, so
// the full build runs only on cold/rebuild paths.

import 'dart:convert';

import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

/// Extracts the plain searchable text of one stored rich-text content
/// value: the `text` of every text/code/link inline value, space-joined.
/// Unknown inline types keep their type and never degrade to text.
String extractContentText(Object? content) {
  if (content is! List<Object?>) {
    return '';
  }
  final parts = <String>[
    for (final inline in content)
      if (inline is Map<String, Object?> && inline['type'] != 'blob') ...[if (inline['text'] is String) inline['text'] as String],
  ];
  return parts.join(' ');
}

/// The index rows of ONE block: its live row plus the property/reference/
/// blob/tombstone/view-placement rows derived from it. An incremental apply
/// replaces exactly these rows for every affected block.
final class BlockIndexRows {
  BlockIndexRows({required this.block, this.properties = const [], this.references = const [], this.blobs = const [], this.tombstone, this.viewPlacements = const []});

  final IndexBlock block;
  final List<IndexProperty> properties;
  final List<IndexReference> references;
  final List<IndexBlob> blobs;
  final IndexTombstone? tombstone;
  final List<IndexViewPlacement> viewPlacements;
}

/// The merge-state indexer.
final class MergeStateIndexer {
  MergeStateIndexer();

  static const String viewPlacementPropPrefix = 'viewPlacement:';

  /// Builds the full replaceable snapshot of [state]. [segments] are the
  /// verified segments the caller merged (carried into the index for
  /// provenance); [availableBlobs] names the blob hashes whose objects are
  /// present in the local blob store — every other referenced object is a
  /// pending waiting state, not an error.
  IndexSnapshot build(MergeState state, {List<IndexSegment> segments = const [], Set<String> availableBlobs = const {}}) {
    final blocks = <IndexBlock>[];
    final properties = <IndexProperty>[];
    final references = <IndexReference>[];
    final tombstones = <IndexTombstone>[];
    final blobs = <IndexBlob>[];
    final viewPlacements = <IndexViewPlacement>[];

    final blockIds = state.blocks.keys.toList()..sort();
    for (final blockId in blockIds) {
      final rows = indexBlock(state, blockId, availableBlobs: availableBlobs);
      blocks.add(rows.block);
      properties.addAll(rows.properties);
      references.addAll(rows.references);
      blobs.addAll(rows.blobs);
      viewPlacements.addAll(rows.viewPlacements);
      if (rows.tombstone != null) {
        tombstones.add(rows.tombstone!);
      }
    }

    return IndexSnapshot(
      blocks: blocks,
      properties: properties,
      references: references,
      conflicts: buildConflicts(state),
      tombstones: tombstones,
      blobs: blobs,
      segments: segments,
      viewPlacements: viewPlacements,
      schemaSnapshotJson: _encode(state.schemasSnapshot()),
    );
  }

  /// The index rows of ONE block of [state] (the per-block unit of the
  /// incremental apply). Deriving a block reads only that block's field
  /// states and the ancestor chain of its displayed placement.
  BlockIndexRows indexBlock(MergeState state, String blockId, {Set<String> availableBlobs = const {}}) {
    final block = state.blocks[blockId]!;
    final properties = <IndexProperty>[];
    final references = <IndexReference>[];
    final blobs = <IndexBlob>[];
    final viewPlacements = <IndexViewPlacement>[];

    final displayedType = _singleHeadValue(block.type);
    final type = displayedType is String ? displayedType : '';
    final isolated = block.identityConflicted;
    final retired = block.retired;

    final placement = (!isolated && !retired) ? state.displayedPlacement(blockId) : null;
    final parent = (!isolated && !retired) ? state.displayedParent(blockId) : null;
    final pageId = (!isolated && !retired) ? _pageOf(state, blockId) : null;

    final contentValue = _singleHeadValue(block.content);

    // -------------------------------------------------------- properties
    final propKeys = block.props.keys.toList()..sort();
    for (final key in propKeys) {
      final fieldState = block.props[key]!;
      if (fieldState.headKeys.length == 1) {
        final headKey = fieldState.headKeys.first;
        final value = fieldState.versions[headKey]!.value;
        if (identical(value, propDeleted)) {
          properties.add(IndexProperty(blockId: blockId, key: key, value: null, version: null, conflicted: false, deleted: true));
        } else {
          properties.add(IndexProperty(blockId: blockId, key: key, value: value, version: headKey, conflicted: false, deleted: false));
        }
      } else {
        // Unresolved value conflict: no displayed value, the competing
        // versions live in the conflicts row.
        properties.add(IndexProperty(blockId: blockId, key: key, value: null, version: null, conflicted: true, deleted: false));
      }
      // Reference-typed property → a typed occurrence (decisions-rationale.md §Block-centric vault and stable identities), only when it
      // holds a single displayed block ID and the SOURCE is part of the
      // displayed tree (retired/isolated blocks never produce refs).
      final resolved = properties.last;
      if (!retired && !isolated && !resolved.conflicted && !resolved.deleted && state.schemas.isReferenceProperty(key) && resolved.value is String) {
        references.add(IndexReference(sourceBlockId: blockId, target: resolved.value as String, kind: 'property-ref', ordinal: references.length));
      }
      // View-scoped placements (decisions-rationale.md §Block-centric vault and stable identities): props.viewPlacement:<viewId>.
      // Only displayed blocks carry view state, like references.
      if (!retired && !isolated && !resolved.conflicted && !resolved.deleted && key.startsWith(viewPlacementPropPrefix) && resolved.value is Map<String, Object?>) {
        viewPlacements.add(IndexViewPlacement(viewId: key.substring(viewPlacementPropPrefix.length), blockId: blockId, dataJson: _encode(resolved.value)));
      }
    }

    // ---------------------------------------------------------- content
    if (!isolated && !retired && contentValue is List<Object?>) {
      var inlineOrdinal = 0;
      for (final inline in contentValue) {
        if (inline is! Map<String, Object?>) {
          continue;
        }
        if (inline['type'] == 'ref' && inline['target'] is String) {
          references.add(IndexReference(sourceBlockId: blockId, target: inline['target'] as String, kind: 'inline-ref', ordinal: inlineOrdinal++));
        }
        if (inline['type'] == 'blob') {
          try {
            final reference = BlobReference.fromJson({
              for (final entry in inline.entries)
                if (entry.key != 'type') entry.key: entry.value,
            });
            blobs.add(
              IndexBlob(
                hash: reference.hash,
                blockId: blockId,
                size: reference.size,
                mime: reference.mime,
                name: reference.name,
                available: availableBlobs.contains(reference.hash),
              ),
            );
          }
          // ignore: avoid_catching_errors
          on ArgumentError catch (_) {
            // A malformed inline that claims to be a blob is a descriptive
            // defect (content-addressed-blobs-v1 §3), never an index error.
          }
        }
      }
    }

    // --------------------------------------------------------- tombstone
    final tombstone = block.tombstone;
    return BlockIndexRows(
      block: IndexBlock(
        blockId: blockId,
        type: type,
        pageId: pageId,
        parentId: parent,
        orderKey: placement?.order,
        placementVersion: placement?.version.canonical,
        createdTx: block.creation.createVersion.canonical,
        retired: retired,
        identityConflicted: isolated,
        text: (isolated || retired) ? '' : extractContentText(contentValue),
      ),
      properties: properties,
      references: references,
      blobs: blobs,
      tombstone: tombstone == null
          ? null
          : IndexTombstone(
              blockId: blockId,
              deleteVersion: tombstone.deleteVersion.canonical,
              baseJson: _encode([for (final base in tombstone.base) base.canonical]),
              retired: block.retired,
            ),
      viewPlacements: viewPlacements,
    );
  }

  /// Every conflict row of [state] (field + derived structural + identity),
  /// in deterministic order. Structural changes can move cycles and
  /// placements anywhere, so a structural apply replaces the whole table;
  /// content-only applies touch only the field rows of their blocks.
  List<IndexConflict> buildConflicts(MergeState state) {
    final conflicts = <IndexConflict>[];
    for (final conflict in state.fieldConflicts) {
      conflicts.add(
        IndexConflict(
          kind: 'field',
          blockId: conflict.blockId,
          field: conflict.field,
          versionsJson: _encode([
            for (final version in conflict.versions)
              {
                'version': version.version.canonical,
                'value': MergeState.encodeStoredValue(version.value),
                'base': [for (final base in version.base) base.canonical],
              },
          ]),
          detailJson: '{}',
        ),
      );
    }
    for (final conflict in state.deriveStructuralConflicts()) {
      conflicts.add(IndexConflict(kind: 'structural', blockId: conflict.blockId, field: '', versionsJson: _encode(conflict.versions), detailJson: _encode(conflict.toJson())));
    }
    final identityIds = state.identityConflicts.keys.toList()..sort();
    for (final blockId in identityIds) {
      conflicts.add(IndexConflict(kind: 'identity', blockId: blockId, field: '', versionsJson: '[]', detailJson: _encode(state.identityConflicts[blockId]!.toJson())));
    }
    conflicts.sort((a, b) {
      final byKind = a.kind.compareTo(b.kind);
      if (byKind != 0) return byKind;
      final byBlock = a.blockId.compareTo(b.blockId);
      if (byBlock != 0) return byBlock;
      return a.field.compareTo(b.field);
    });
    return conflicts;
  }

  /// The page root above [blockId]: the highest displayed ancestor with a
  /// null structural parent. Only `type == 'page'` roots count; a subtree
  /// displayed at the vault root under a non-page block belongs to no page.
  String? _pageOf(MergeState state, String blockId) {
    var current = blockId;
    var guard = 0;
    while (true) {
      if (++guard > 100000) {
        return null; // defensive: merge-state cycle protection
      }
      final parent = state.displayedParent(current);
      if (parent == null) {
        final typeState = state.blocks[current]?.type;
        final type = typeState == null ? null : _singleHeadValue(typeState);
        return type == 'page' ? current : null;
      }
      current = parent;
    }
  }

  Object? _singleHeadValue(FieldMergeState fieldState) {
    if (fieldState.headKeys.length != 1) {
      return null;
    }
    return fieldState.versions[fieldState.headKeys.first]?.value;
  }

  static String _encode(Object? value) => utf8.decode(canonicalJson.encode(value));
}
