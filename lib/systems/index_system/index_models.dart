// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Plain data of the rebuildable derived index (decisions-rationale.md §Local writer state and rebuildable index). Everything here is sendable
// across isolates and free of sqlite3 or Flutter imports: the SQLite store
// (index_store.dart) turns these rows into tables, the indexer
// (merge_state_indexer.dart) produces them from a merge-state, and the
// system facade (index_system.dart) moves them across the worker-isolate
// boundary. These models are a cache: no irreplaceable writer state
// (own seq/head, outbox, WAL of unsaved branches) ever appears here.

/// The live displayed state of one block, with the provenance queries need:
/// creation transaction, retirement/identity-conflict flags, and the
/// extracted searchable text of its displayed content.
final class IndexBlock {
  IndexBlock({
    required this.blockId,
    required this.type,
    required this.pageId,
    required this.parentId,
    required this.orderKey,
    required this.placementVersion,
    required this.createdTx,
    required this.retired,
    required this.identityConflicted,
    required this.text,
  });

  final String blockId;
  final String type;

  /// The page root block this block is displayed under, or null when the
  /// block is outside every page (retired, identity-conflicted, orphaned).
  final String? pageId;

  /// The displayed structural parent; null at the vault root (page roots)
  /// and for blocks without a displayed placement.
  final String? parentId;
  final String? orderKey;

  /// The displayed placement version — the merge-state provenance of the
  /// displayed structure (openspec/reference/sync-transactions-v3.md §7).
  final String? placementVersion;

  /// The transaction that created the block (canonical ID).
  final String createdTx;
  final bool retired;
  final bool identityConflicted;

  /// Plain-text extraction of the displayed content for FTS/LIKE search.
  final String text;
}

/// One typed property value of one block, with its head-version provenance
/// and conflict flag. `value` is the displayed (single-head) value; deleted
/// and conflicting properties carry the flag and no resolved value.
final class IndexProperty {
  IndexProperty({required this.blockId, required this.key, required this.value, required this.version, required this.conflicted, required this.deleted});

  final String blockId;
  final String key;
  final Object? value;

  /// Canonical version ID of the displayed head; null when the property is
  /// deleted or unresolved.
  final String? version;
  final bool conflicted;
  final bool deleted;
}

/// One typed reference occurrence from [sourceBlockId] to [target]. A
/// reference renders the target block's home content; it never becomes a
/// second structural parent (decisions-rationale.md §Block-centric vault and stable identities).
final class IndexReference {
  IndexReference({required this.sourceBlockId, required this.target, required this.kind, required this.ordinal});

  final String sourceBlockId;
  final String target;

  /// `inline-ref` — a `ref` inline value in the block's content;
  /// `property-ref` — a reference-typed property (block schema `reference`).
  final String kind;

  /// Position among the block's references of this kind, for stable
  /// occurrence ordering.
  final int ordinal;
}

/// One conflict known to merge-state: a live value conflict, a derived
/// structural conflict, or a global identity collision. The involved
/// version IDs and deterministic detail JSON keep enough provenance for a
/// reader to display and resolve them.
final class IndexConflict {
  IndexConflict({required this.kind, required this.blockId, required this.field, required this.versionsJson, required this.detailJson});

  final String kind;
  final String blockId;

  /// The merge-state field (`type`, `content`, `props.<key>`, `placement`,
  /// `@delete`) or empty for identity conflicts.
  final String field;
  final String versionsJson;
  final String detailJson;
}

/// The permanent deletion record of one block (openspec/reference/sync-transactions-v3.md §4, §13).
final class IndexTombstone {
  IndexTombstone({required this.blockId, required this.deleteVersion, required this.baseJson, required this.retired});

  final String blockId;
  final String deleteVersion;
  final String baseJson;
  final bool retired;
}

/// One blob reference with its local availability (content-addressed-blobs-v1
/// §5: a missing object is a waiting state, never an error).
final class IndexBlob {
  IndexBlob({required this.hash, required this.blockId, required this.size, required this.mime, required this.name, required this.available});

  final String hash;
  final String blockId;
  final int size;
  final String? mime;
  final String? name;
  final bool available;
}

/// One verified segment of one stream, as accepted by the position tracker.
final class IndexSegment {
  IndexSegment({
    required this.streamId,
    required this.segmentId,
    required this.firstSeq,
    required this.lastSeq,
    required this.fileHash,
    required this.sealed,
    required this.coveredBytes,
  });

  final String streamId;
  final String segmentId;
  final int firstSeq;
  final int lastSeq;

  /// Raw SHA-256 of the exact file bytes: a transport/revision digest only,
  /// never a signing input or head identity.
  final String fileHash;

  /// `true` for an immutable sealed file, `false` for the active file. Both
  /// hold the same signed bytes for one logical prefix.
  final bool sealed;
  final int coveredBytes;
}

/// A cached remote verification position (openspec/reference/sync-transactions-v3.md §10). Losing these rows with the
/// index is the accepted rollback risk; the owner's own writer state lives
/// in `.noetec/state.sqlite` and is never stored here. The head is stored as
/// its verified content identity — never a raw file digest.
final class IndexStreamPosition {
  IndexStreamPosition({
    required this.streamId,
    required this.lastVerifiedSeq,
    required this.segmentId,
    required this.firstSeq,
    required this.contentHash,
    required this.coveredBytes,
    required this.isActive,
    required this.suspended,
  });

  final String streamId;
  final int lastVerifiedSeq;
  final String segmentId;
  final int firstSeq;

  /// SHA-256 hex of the domain-separated exact covered prefix of the head.
  final String contentHash;
  final int coveredBytes;

  /// `true` when the head is the live active file (in-place growth is
  /// provable), `false` for a sealed head.
  final bool isActive;
  final bool suspended;
}

/// A view-specific placement of one block (decisions-rationale.md §Block-centric vault and stable identities: placement belongs to
/// the `(viewId, blockId)` context). The current convention stores these as
/// `props.viewPlacement:<viewId>` JSON values; the indexer extracts them
/// into this table.
final class IndexViewPlacement {
  IndexViewPlacement({required this.viewId, required this.blockId, required this.dataJson});

  final String viewId;
  final String blockId;
  final String dataJson;
}

/// The full replaceable content of the index: everything derived from one
/// merge-state snapshot. Stream positions are NOT part of a snapshot — they
/// are cached knowledge with their own lifecycle and survive content
/// replacement (they only change through savePositions during a rebuild).
final class IndexSnapshot {
  IndexSnapshot({
    List<IndexBlock> blocks = const [],
    List<IndexProperty> properties = const [],
    List<IndexReference> references = const [],
    List<IndexConflict> conflicts = const [],
    List<IndexTombstone> tombstones = const [],
    List<IndexBlob> blobs = const [],
    List<IndexSegment> segments = const [],
    List<IndexViewPlacement> viewPlacements = const [],
    this.schemaSnapshotJson = '{}',
  }) : blocks = List.unmodifiable(blocks),
       properties = List.unmodifiable(properties),
       references = List.unmodifiable(references),
       conflicts = List.unmodifiable(conflicts),
       tombstones = List.unmodifiable(tombstones),
       blobs = List.unmodifiable(blobs),
       segments = List.unmodifiable(segments),
       viewPlacements = List.unmodifiable(viewPlacements);

  final List<IndexBlock> blocks;
  final List<IndexProperty> properties;
  final List<IndexReference> references;
  final List<IndexConflict> conflicts;
  final List<IndexTombstone> tombstones;
  final List<IndexBlob> blobs;
  final List<IndexSegment> segments;
  final List<IndexViewPlacement> viewPlacements;

  /// The deterministic merge schema snapshot the state was merged under
  /// (MergeState.schemasSnapshot()), for diagnostics.
  final String schemaSnapshotJson;
}

/// One INCREMENTAL mutation of the derived index: the rows of the blocks one
/// applied transaction set touched (a block and, for structural changes, its
/// whole displayed subtree — page/parent propagation), and the conflict/segment
/// rows to replace. The
/// store applies everything in ONE SQL transaction together with the
/// normalized merge-state cache patch and (when supplied) the cached stream
/// positions, so a crash can never leave state, cache, and positions
/// inconsistent.
final class IndexIncrementalPatch {
  IndexIncrementalPatch({
    List<String> blockIds = const [],
    List<IndexBlock> blocks = const [],
    List<IndexProperty> properties = const [],
    List<IndexReference> references = const [],
    List<IndexTombstone> tombstones = const [],
    List<IndexBlob> blobs = const [],
    List<IndexViewPlacement> viewPlacements = const [],
    List<IndexConflict> conflicts = const [],
    this.replaceAllConflicts = false,
    List<IndexSegment> segments = const [],
    this.schemaSnapshotJson = '{}',
  }) : blockIds = List.unmodifiable(blockIds),
       blocks = List.unmodifiable(blocks),
       properties = List.unmodifiable(properties),
       references = List.unmodifiable(references),
       tombstones = List.unmodifiable(tombstones),
       blobs = List.unmodifiable(blobs),
       viewPlacements = List.unmodifiable(viewPlacements),
       conflicts = List.unmodifiable(conflicts),
       segments = List.unmodifiable(segments);

  /// Every block whose derived rows this patch replaces (affected set,
  /// including propagated descendants).
  final List<String> blockIds;

  final List<IndexBlock> blocks;
  final List<IndexProperty> properties;
  final List<IndexReference> references;
  final List<IndexTombstone> tombstones;
  final List<IndexBlob> blobs;
  final List<IndexViewPlacement> viewPlacements;

  /// The conflict rows to (re)write: the full set when [replaceAllConflicts]
  /// is true (a structural change can move cycles/placements anywhere), or
  /// only the field-conflict rows of the affected blocks otherwise.
  final List<IndexConflict> conflicts;
  final bool replaceAllConflicts;

  /// Segments to upsert (verified deliveries of a sync round).
  final List<IndexSegment> segments;

  final String schemaSnapshotJson;
}

/// The normalized merge-state cache rows one incremental apply rewrites:
/// the affected block rows, the new transaction-summary rows, and (only when
/// a structural change could have moved identity state) the identity
/// conflict list. Schemas are re-encoded from the live registry on every
/// apply — the schema set is tiny and keeps the meta row self-describing.
final class MergeStateCachePatch {
  MergeStateCachePatch({required this.schemasJson, this.upsertBlocks = const {}, this.streamHeads = const {}, this.identityConflictsJson});

  final String schemasJson;
  final Map<String, String> upsertBlocks;
  final Map<String, int> streamHeads;

  /// Null means "identity conflicts unchanged" (content-only apply).
  final String? identityConflictsJson;
}

// ------------------------------------------------------------------ queries

/// Built-in date-typed property keys rendered by the calendar (vision:
/// Built-in calendar): a block appears on a date ONLY through one of these
/// explicit keys — arbitrary strings that happen to look like dates are
/// never interpreted.
const Set<String> calendarDatePropertyKeys = {'start', 'end', 'deadline', 'date'};

/// The calendar date of one property value, or null when the key is not a
/// date-typed key or the value is not a real date. A `yyyy-mm-dd` value is
/// validated as an actual calendar date (not just its shape); ISO-8601
/// datetimes are normalized to their date part.
String? calendarDateOfProperty(String key, Object? value) {
  if (!calendarDatePropertyKeys.contains(key) || value is! String || value.isEmpty) {
    return null;
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null) {
    return null;
  }
  final iso = parsed.toIso8601String();
  if (iso.length < 10 || iso[4] != '-' || iso[7] != '-') {
    return null;
  }
  final date = iso.substring(0, 10);
  // Round-trip: a full-date string is accepted only when it IS that date,
  // so malformed shapes like 2026-02-30 never become calendar entries.
  return RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value) ? (date == value ? value : null) : date;
}

/// A computed block query (vision: query blocks, filtered live views).
/// Results are computed from the index on every call — query results are
/// NEVER materialized into the block tree (decisions-rationale.md §Block-centric vault and stable identities).
final class BlockQuery {
  const BlockQuery({this.type, this.props = const {}, this.text, this.limit = 200});

  /// Only blocks of this type.
  final String? type;

  /// Equality filters on typed property values.
  final Map<String, Object?> props;

  /// Free-text filter over the block's extracted text (case-sensitive LIKE
  /// substring).
  final String? text;

  final int limit;
}

/// One computed query result: the home block and its page. Block IDs are
/// globally stable, so a result is always the home block — rendering it
/// elsewhere is an occurrence, not a copy.
final class BlockQueryHit {
  BlockQueryHit({required this.blockId, required this.pageId, required this.type});

  final String blockId;
  final String? pageId;
  final String type;
}

/// One backlink: a block whose content or reference property points at the
/// queried ID. The occurrence leads to the TARGET's home block; the source
/// is where the reference is rendered.
final class Backlink {
  Backlink({required this.sourceBlockId, required this.sourcePageId, required this.sourceType, required this.kind});

  final String sourceBlockId;
  final String? sourcePageId;
  final String sourceType;
  final String kind;
}

/// One full-text hit.
final class SearchHit {
  SearchHit({required this.blockId, required this.pageId, required this.type});

  final String blockId;
  final String? pageId;
  final String type;
}

/// One calendar entry: a block carrying an explicit ISO date property whose
/// date falls inside the requested range.
final class CalendarEntry {
  CalendarEntry({required this.blockId, required this.pageId, required this.type, required this.propKey, required this.date});

  final String blockId;
  final String? pageId;
  final String type;

  /// The date property key — one of the built-in date keys
  /// ([calendarDatePropertyKeys]).
  final String propKey;

  /// Normalized `yyyy-mm-dd`.
  final String date;
}

/// One occurrence resolved from a ref/query block: the home block a reader
/// should render. Occurrences are computed from the index and lead to the
/// home block; nothing is written back into the tree (decisions-rationale.md §Block-centric vault and stable identities).
final class Occurrence {
  Occurrence({required this.homeBlockId, required this.homePageId, required this.homeType});

  final String homeBlockId;
  final String? homePageId;
  final String homeType;
}

/// The outcome of one index rebuild.
final class IndexRebuildSummary {
  IndexRebuildSummary({required this.appliedTransactions, required this.pendingTransactions, required List<String> rejections, required this.blockCount, required this.indexedAtMs})
    : rejections = List.unmodifiable(rejections);

  final int appliedTransactions;
  final int pendingTransactions;
  final List<String> rejections;

  /// Block rows written by this operation: all blocks of the snapshot for a
  /// full rebuild, or the affected block set for an incremental apply.
  final int blockCount;
  final int indexedAtMs;
}
