// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The JSON page projection writer (STORAGE_REDESIGN_PLAN.md §6, §12 step 5):
// derives canonical page v4 files from merge-state through ProjectionRebuilder
// and publishes them with temp + atomic rename (the old/new guarantee of
// sync-transactions-v3 §9.1 applies to projections just as to segments — one
// serialization is never assumed atomic). Projections are DERIVED: the journal
// is the authority, so a crash before the rename is healed by the next
// rebuild/recovery pass, never by reading the projection back into history.
//
// External edits (plan §6): an existing projection whose bytes differ from
// the canonical rebuild is an EXTERNAL version, never a silent overwrite.
// Its original bytes are backed up under the LOCAL `.noetec/backups/` before
// anything touches the file; a syntactically invalid v4 projection stops the
// rebuild with [ExternalProjectionInvalidException] and the file stays
// untouched for explicit repair. Backups live outside `.sync` and are never
// synchronized.
//
// All native paths are built with package:path; canonical document paths stay
// slash-separated (pages/<file>).

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:noetec/service/page_v4_file_name.dart';
import 'package:noetec/systems/page_system/page_v4_codec.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';
import 'package:path/path.dart' as p;

/// An existing projection file was modified outside the app and is not a
/// syntactically valid page v4 document. The file is NOT overwritten or
/// repaired implicitly; the caller surfaces an explicit recovery state.
final class ExternalProjectionInvalidException implements Exception {
  ExternalProjectionInvalidException(this.path);

  final String path;

  @override
  String toString() =>
      'ExternalProjectionInvalidException: the projection at "$path" was changed externally and is not a valid noetec page v4 document; it is preserved for repair and was not overwritten';
}

/// Writes, renames, backs up, and removes `pages/<safeTitle>.<pageId>.noetec.json`
/// projections.
class PageProjectionWriter {
  PageProjectionWriter({ProjectionRebuilder? rebuilder}) : _rebuilder = rebuilder ?? ProjectionRebuilder();

  static final Logger _log = Logger('PageProjectionWriter');

  final ProjectionRebuilder _rebuilder;

  /// Rebuilds the projections of [pageIds] from [state]. Pages whose root no
  /// longer resolves (fully retired/unknown) are skipped. Returns the
  /// canonical document paths that were written.
  Future<List<String>> writePages(MergeState state, Set<String> pageIds, String vaultRoot) async {
    final written = <String>[];
    final sorted = pageIds.toList()..sort();
    for (final pageId in sorted) {
      final page = _rebuilder.rebuildPage(state, pageId);
      if (page == null) continue;
      final docPath = await _writePage(vaultRoot, pageId, page);
      if (docPath != null) written.add(docPath);
    }
    return written;
  }

  /// Every live page root of [state], for the full-rebuild path after a
  /// crash or an index reset.
  Set<String> allPageIds(MergeState state) => _rebuilder.pageRoots(state).toSet();

  /// Removes the projections of page roots that are provably retired in
  /// [state] (the delete transaction is in accepted history). Files whose ID
  /// is unknown to merge-state are external to the journal and are never
  /// touched. The removed file is backed up first (§6 external-version
  /// rules). Returns the removed page ids.
  Future<Set<String>> removeRetiredPages(MergeState state, String vaultRoot, {Set<String>? only}) async {
    final removed = <String>{};
    final pagesDir = Directory(p.join(vaultRoot, 'pages'));
    if (!await pagesDir.exists()) return removed;
    await for (final entity in pagesDir.list()) {
      if (entity is! File) continue;
      final parsed = PageV4FileName.parse(p.basename(entity.path));
      if (parsed == null) continue;
      final pageId = parsed.pageId;
      if (only != null && !only.contains(pageId)) continue;
      final block = state.blocks[pageId];
      if (block == null || !block.retired) continue; // unknown or still live
      await _backupOriginal(vaultRoot, entity.path, await entity.readAsBytes());
      await entity.delete();
      removed.add(pageId);
      _log.info('removed the projection of retired page $pageId (backed up under .noetec/backups)');
    }
    return removed;
  }

  Future<String?> _writePage(String vaultRoot, String pageId, RebuiltPage page) async {
    final title = page.rootProps['title'];
    final fileName = PageV4FileName.build(title is String && title.isNotEmpty ? title : 'untitled', pageId);
    final pagesDir = p.join(vaultRoot, 'pages');
    final target = p.join(pagesDir, fileName);
    final canonicalPath = PageV4FileName.documentPath(fileName);

    final bytes = _rebuilder.projectionBytes(page);
    final existing = await findProjectionFile(pagesDir, pageId);
    if (existing != null) {
      final existingBytes = await File(existing).readAsBytes();
      if (listEquals(existingBytes, bytes)) {
        // Already canonical: nothing to write, and the name already matches
        // or the title part differs only cosmetically from what was shipped.
        return canonicalPath;
      }
      // §6 external/stale semantics: the file on disk is not the revision we
      // derived. A syntactically invalid projection is NEVER replaced; a
      // valid one is preserved as a backup before the rebuild takes over.
      try {
        PageV4Codec.decode(existingBytes);
      } on PageV4Exception {
        throw ExternalProjectionInvalidException(existing);
      }
      await _backupOriginal(vaultRoot, existing, existingBytes);
      if (p.normalize(existing) != p.normalize(target)) {
        // The title changed (or the file was renamed): move the projection
        // to its canonical name after the backup, so readers never see two
        // projections for one page.
        await File(existing).rename(target);
      }
    }

    try {
      await _publishAtomic(target, bytes);
    } on Object catch (error, stackTrace) {
      _log.severe('failed to write page projection $canonicalPath', error, stackTrace);
      rethrow;
    }
    return canonicalPath;
  }

  /// Locates the projection file of [pageId] under [pagesDir] by its
  /// `.<pageId>.noetec.json` suffix, regardless of the title part.
  static Future<String?> findProjectionFile(String pagesDir, String pageId) async {
    final dir = Directory(pagesDir);
    if (!await dir.exists()) return null;
    final suffix = '.$pageId${PageV4FileName.extension}';
    await for (final entity in dir.list()) {
      if (entity is File && p.basename(entity.path).endsWith(suffix)) {
        return entity.path;
      }
    }
    return null;
  }

  /// The canonical document path a page's projection should have, or null
  /// when the page root does not resolve.
  String? canonicalDocumentPath(MergeState state, String pageId) {
    final page = _rebuilder.rebuildPage(state, pageId);
    if (page == null) return null;
    final title = page.rootProps['title'];
    final fileName = PageV4FileName.build(title is String && title.isNotEmpty ? title : 'untitled', pageId);
    return PageV4FileName.documentPath(fileName);
  }

  /// Backs up the exact original bytes of an externally modified projection
  /// under the LOCAL `.noetec/backups/pages/` (never inside `.sync`). The
  /// backup is written before the target is touched; a crash between the
  /// backup and the publish leaves both the backup and the original intact.
  Future<void> _backupOriginal(String vaultRoot, String originalPath, List<int> bytes) async {
    final backupsDir = p.join(vaultRoot, '.noetec', 'backups', 'pages');
    await Directory(backupsDir).create(recursive: true);
    final backupPath = p.join(backupsDir, p.basename(originalPath));
    final temp = File('$backupPath.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}');
    await temp.writeAsBytes(bytes, flush: true);
    await temp.rename(backupPath);
  }

  Future<void> _publishAtomic(String path, List<int> bytes) async {
    final directory = p.dirname(path);
    await Directory(directory).create(recursive: true);
    final tempPath = p.join(directory, '.${p.basename(path)}.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}');
    final temp = File(tempPath);
    try {
      await temp.writeAsBytes(bytes, flush: true);
      final targetType = await FileSystemEntity.type(path);
      if (targetType != FileSystemEntityType.notFound && targetType != FileSystemEntityType.file) {
        throw FileSystemException('refusing to publish over a non-file target', path);
      }
      await temp.rename(path);
    } catch (_) {
      try {
        if (temp.existsSync()) temp.deleteSync();
      } on FileSystemException {
        // Cleanup is best-effort; the publish error is the one worth keeping.
      }
      rethrow;
    }
  }
}

/// Resolves the owning page root of [blockId] in [state]: the nearest
/// ancestor (or the block itself) that lives at the virtual vault root.
/// Returns null when the block is unknown or its chain cannot be resolved.
/// Retired blocks keep their last placement, so deletions still resolve to
/// the page that held the block.
String? owningPageId(MergeState state, String blockId) {
  var current = blockId;
  final guard = <String>{};
  while (true) {
    if (!guard.add(current)) return null;
    final block = state.blocks[current];
    if (block == null) return null;
    String? parent = state.displayedParent(current);
    if (parent == null && block.retired && !block.identityConflicted) {
      // Displayed reads hide retired blocks; the placement family's head
      // still names the structural parent the block belonged to.
      final placement = block.placement;
      if (placement.headKeys.isNotEmpty) {
        final value = placement.versions[placement.headKeys.first]?.value;
        if (value is Map<String, Object?>) {
          parent = value['parent'] as String?;
        }
      }
    }
    if (parent == null) {
      // Direct child of the virtual vault root: only page roots live here.
      final type = state.blocks[current]?.type;
      final value = type != null && type.headKeys.length == 1 ? type.versions[type.headKeys.first]?.value : null;
      return value == 'page' ? current : null;
    }
    current = parent;
  }
}
