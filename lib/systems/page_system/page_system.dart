// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/page/schema/page_document.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/document_paths.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/service/page_v4_file_name.dart';
import 'package:noetec/systems/page_system/page_action_dispatcher.dart';
import 'package:noetec/systems/page_system/page_clipboard_subsystem.dart';
import 'package:noetec/systems/page_system/page_editing_subsystem.dart';
import 'package:noetec/systems/page_system/page_selection_subsystem.dart';
import 'package:noetec/systems/page_system/page_v4_codec.dart';
import 'package:noetec/systems/vault/closing_event.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

final class SessionState {
  final List<String> openPagePaths;
  final String? activePagePath;

  const SessionState({required this.openPagePaths, this.activePagePath});

  Map<String, dynamic> toJson() => {'open_pages': openPagePaths, 'active_page': activePagePath};

  factory SessionState.fromJson(Map<String, dynamic> json) =>
      SessionState(openPagePaths: (json['open_pages'] as List).cast<String>(), activePagePath: json['active_page'] as String?);
}

/// The page system over the block-centric JSON v4 storage
// (STORAGE_REDESIGN_PLAN.md этап 7, docs/contracts/page-file-format-v4.md).
// Pages load ONLY the strict canonical `<safeTitle>.<pageId>.noetec.json`
// projection; the journal in `.sync` is the authority and the only writer of
// authoritative content. There is no Markdown input path: external edits of a
// projection are a divergence the stale-source guard refuses to overwrite,
// and the file is rebuilt from merge-state instead.
class PageSystem {
  final Logger _log = Logger('PageSystem');

  final Map<String, PageEntity> openPages = {};
  final ValueNotifier<String?> activePageId = ValueNotifier(null);
  final ValueNotifier<int> openPagesVersion = ValueNotifier(0);

  final IIdService _idService;
  final IFileSystemService _fileSystem;
  final VaultSystem _vaultSystem;

  /// Awaits the storage runtime (SyncV3System) bind/recovery before page IO;
  /// wired lazily from the composition root to avoid the DI cycle.
  final Future<void> Function()? storageReady;

  final PageActionDispatcher actionDispatcher = PageActionDispatcher();

  String? _vaultRootPath;
  final Map<String, String> _pathToPageId = {};

  /// Raw file content each open page was loaded from, keyed by page id. A
  /// save verifies the source revision being replaced (§"Save and recovery"):
  /// when the file no longer matches what was read, overwriting is refused.
  final Map<String, String> _loadedSource = {};

  final _pageOpenedController = StreamController<(String pageId, String relativePath)>.broadcast(sync: true);
  Stream<(String pageId, String relativePath)> get pageOpened => _pageOpenedController.stream;

  final _pageClosedController = StreamController<String>.broadcast(sync: true);
  Stream<String> get pageClosed => _pageClosedController.stream;

  final _pageCreatedController = StreamController<(String pageId, String relativePath)>.broadcast(sync: true);
  Stream<(String pageId, String relativePath)> get pageCreated => _pageCreatedController.stream;

  /// Recovery hook awaited by [loadPage] before the page becomes available:
  /// the page is registered in [openPages] but [pageOpened] is published only
  /// after the handler returns, so the editor recovery (unsaved-branch WAL)
  /// replays before any edit dispatched right after the open.
  Future<void> Function(String pageId, String relativePath)? pageRecoveryHandler;

  late final PageEditingSubsystem editing;
  late final PageSelectionSubsystem selection;
  late final PageClipboardSubsystem clipboard;

  StreamSubscription<ClosingEvent>? _closingSubscription;
  StreamSubscription<VaultEntity>? _vaultCreatedSubscription;

  PageSystem(this._idService, this._fileSystem, this._vaultSystem, {this.storageReady}) {
    editing = PageEditingSubsystem(this, _idService, actionDispatcher);
    selection = PageSelectionSubsystem(this);
    clipboard = PageClipboardSubsystem(this, _idService);
    _closingSubscription = _vaultSystem.closing.listen(_onClosing);
    _vaultSystem.currentVault.addListener(_onVaultChanged);
    _vaultCreatedSubscription = _vaultSystem.vaultCreated.listen(_onVaultCreated);
  }

  void _onVaultChanged() {
    final vault = _vaultSystem.currentVault.value;
    if (vault != null) {
      _vaultRootPath = vault.rootPath;
      unawaited(restoreSession());
    } else {
      clearAllPages();
      _vaultRootPath = null;
    }
  }

  Future<void> _onVaultCreated(VaultEntity vault) async {
    _vaultRootPath = vault.rootPath;
    await initializeForNewVault();
  }

  /// Opens the welcome projection of a fresh vault. The welcome page itself is
  /// created by the storage runtime as an ordinary signed journal transaction
  /// after the owner bootstrap; this only loads the derived projection.
  Future<void> initializeForNewVault() async {
    final ready = storageReady;
    if (ready != null) {
      await ready();
    }
    if (_vaultRootPath == null) return;
    try {
      final pagesDir = p.join(_vaultRootPath!, 'pages');
      String? welcomePath;
      await for (final entity in Directory(pagesDir).list()) {
        if (entity is File && p.basename(entity.path).startsWith('welcome.') && entity.path.endsWith(PageV4FileName.extension)) {
          welcomePath = relativeDocumentPath(entity.path, from: _vaultRootPath!);
          break;
        }
      }
      if (welcomePath == null) return;
      final page = await loadPage(welcomePath);
      _pageCreatedController.add((page.id, welcomePath));
      await saveSession();
    } on Object {
      // A missing welcome projection does not make the vault unusable; the
      // page can be created from the panel.
    }
  }

  void _onClosing(ClosingEvent event) {
    event.waitFor(saveSession());
  }

  PageEntity? getActivePage() {
    final id = activePageId.value;
    if (id == null) return null;
    return openPages[id];
  }

  /// Replaces the in-memory model and the source baseline of the open page at
  /// [relativePath] with [raw] — the exact projection bytes the storage
  /// runtime just wrote from merge-state. Only clean pages are refreshed
  /// (caller's responsibility); the external-change guard is not weakened:
  /// the revision must carry the same page identity.
  ///
  /// Throws [SyncedRevisionAdoptionException] when the page is not open or
  /// the written page record carries a different identity.
  Future<String> adoptSyncedRevision(String relativePath, String raw) async {
    final pageId = _pathToPageId[relativePath];
    final page = pageId == null ? null : openPages[pageId];
    if (pageId == null || page == null) {
      throw SyncedRevisionAdoptionException(relativePath, 'the page is not open');
    }

    final document = PageV4Codec.decode(utf8.encode(raw));
    if (document.pageId != pageId) {
      throw SyncedRevisionAdoptionException(relativePath, 'the written record carries page id "${document.pageId}", expected "$pageId"');
    }

    final refreshed = _buildPageEntity(document, relativePath);
    page.dispose();
    openPages[pageId] = refreshed;
    _loadedSource[pageId] = raw;
    openPagesVersion.value++;
    return pageId;
  }

  void setActivePage(String pageId) {
    activePageId.value = pageId;
    unawaited(saveSession());
  }

  /// Loads and parses one strict page v4 projection. The document id is the
  /// page identity; the root block lives only in the envelope ([props]),
  /// direct children carry no `parent` member, deeper blocks reference another
  /// block of the same page.
  Future<PageEntity> loadPage(String relativePath) async {
    final existingId = _pathToPageId[relativePath];
    if (existingId != null && openPages.containsKey(existingId)) {
      final page = openPages[existingId]!;
      activePageId.value = page.id;
      await saveSession();
      return page;
    }

    final ready = storageReady;
    if (ready != null) {
      await ready();
    }

    final absolutePath = p.normalize(resolveDocumentPath(_vaultRootPath!, relativePath));
    final raw = await _fileSystem.readFile(absolutePath);
    late final PageDocument document;
    try {
      document = PageV4Codec.decode(utf8.encode(raw));
    } on PageV4Exception catch (error) {
      throw PageLoadException(
        relativePath,
        'the page file is not a valid noetec page v4 projection: ${error.message}. It is not overwritten; repair or restore it from another device.',
      );
    }

    final page = _buildPageEntity(document, relativePath);

    openPages[page.id] = page;
    _loadedSource[page.id] = raw;
    _pathToPageId[relativePath] = page.id;
    activePageId.value = page.id;

    // Recovery runs before pageOpened is published: listeners observe the
    // fully replayed page and cannot insert edits ahead of the WAL.
    final recovery = pageRecoveryHandler;
    if (recovery != null) {
      await recovery(page.id, relativePath);
    }

    _pageOpenedController.add((page.id, relativePath));
    openPagesVersion.value++;

    await saveSession();

    return page;
  }

  PageEntity _buildPageEntity(PageDocument document, String relativePath) {
    final page = PageEntity(id: document.pageId, relativePath: relativePath, rootProps: document.props == null ? {} : Map.of(document.props!));

    final byId = <String, PageBlock>{for (final block in document.blocks) block.id: block};
    final entityById = <String, BlockEntity>{};

    // Children grouped by parent link, each group in document order, so the
    // recursive build below does not rescan the whole block list per node.
    final childrenByParent = <String, List<PageBlock>>{};
    for (final block in document.blocks) {
      final parentId = block.parentId;
      if (parentId != null && byId.containsKey(parentId)) {
        (childrenByParent[parentId] ??= []).add(block);
      }
    }

    BlockEntity build(PageBlock block) {
      final existing = entityById[block.id];
      if (existing != null) return existing;
      final mappedSegments = [
        // Preserve the FULL inline object: its type and every unknown field
        // rides in extraFields (sans the text payload) so an unrelated edit
        // later round-trips ref/blob/unknown inlines byte-for-byte.
        for (final inline in block.segments ?? const <InlineValue>[])
          TextSegment(text: inline.fields['text'] as String? ?? '', extraFields: <String, dynamic>{'type': inline.type, ...inline.fields}..remove('text')),
      ];
      final entity = TextBlockEntity(
        id: block.id,
        parentId: block.parentId,
        segments: mappedSegments.isEmpty ? const [TextSegment(text: '')] : mappedSegments,
        props: block.props == null ? null : Map.of(block.props!),
        wireType: block.type,
      );
      entityById[block.id] = entity;
      // Resolve children from the parent links (document order is preorder;
      // children may appear after their parent or, through stale files, in
      // any order — parent links are the structure).
      for (final child in childrenByParent[block.id] ?? const <PageBlock>[]) {
        entity.children.add(build(child));
      }
      return entity;
    }

    for (final block in document.blocks) {
      if (block.parentId == null || !byId.containsKey(block.parentId)) {
        page.rootBlocks.add(build(block));
      }
    }
    page.blocks.addAll(entityById);
    return page;
  }

  void closePage(String pageId) {
    final page = openPages.remove(pageId);
    if (page != null) {
      _pathToPageId.remove(page.relativePath);
      _loadedSource.remove(pageId);
      page.dispose();
      _pageClosedController.add(pageId);
      openPagesVersion.value++;
    }

    if (activePageId.value == pageId) {
      activePageId.value = openPages.keys.isEmpty ? null : openPages.keys.first;
    }
    unawaited(saveSession());
  }

  void clearAllPages() {
    for (final page in openPages.values) {
      page.dispose();
    }
    openPages.clear();
    _pathToPageId.clear();
    _loadedSource.clear();
    activePageId.value = null;
    openPagesVersion.value++;
  }

  static const _sessionFile = '.noetec/session.json';

  Future<void> saveSession() async {
    if (_vaultRootPath == null) return;
    final openPaths = openPages.values.map((page) => page.relativePath).toList();
    final activePage = getActivePage();
    final state = SessionState(openPagePaths: openPaths, activePagePath: activePage?.relativePath);
    await _fileSystem.writeFile(resolveDocumentPath(_vaultRootPath!, _sessionFile), jsonEncode(state.toJson()));
  }

  Future<void> restoreSession() async {
    if (_vaultRootPath == null) return;
    final ready = storageReady;
    if (ready != null) {
      await ready();
    }
    final filePath = resolveDocumentPath(_vaultRootPath!, _sessionFile);
    if (!await _fileSystem.fileExists(filePath)) return;
    try {
      final raw = await _fileSystem.readFile(filePath);
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final state = SessionState.fromJson(json);
      for (final relativePath in state.openPagePaths) {
        try {
          await loadPage(relativePath);
        } catch (error) {
          _log.warning('restoreSession could not reopen "$relativePath": $error');
        }
      }
      if (state.activePagePath != null) {
        try {
          await loadPage(state.activePagePath!);
        } catch (error) {
          _log.warning('restoreSession could not reopen "${state.activePagePath}": $error');
        }
      }
    } catch (error) {
      _log.warning('restoreSession could not read the session file: $error');
    }
  }

  /// The raw source the open [pageId] was loaded from or last adopted.
  String? loadedSourceOf(String pageId) => _loadedSource[pageId];

  void dispose() {
    _closingSubscription?.cancel();
    _vaultCreatedSubscription?.cancel();
    _vaultSystem.currentVault.removeListener(_onVaultChanged);
    _pageOpenedController.close();
    _pageClosedController.close();
    _pageCreatedController.close();
    for (final page in openPages.values) {
      page.dispose();
    }
    openPages.clear();
    activePageId.dispose();
  }
}

/// Thrown when a page projection cannot be loaded: the file is not a valid
/// page v4 document. The file is NOT overwritten or repaired implicitly;
/// the journal remains the authority and the projection rebuilds after the
/// next merge.
class PageLoadException implements Exception {
  PageLoadException(this.relativePath, this.reason);

  final String relativePath;
  final String reason;

  @override
  String toString() => 'PageLoadException: $relativePath: $reason';
}

/// Thrown when a synced revision cannot be adopted safely: the page is not
/// open, or the written page record carries a different identity. Callers
/// must keep the conflict guard in that case instead of adopting.
class SyncedRevisionAdoptionException implements Exception {
  SyncedRevisionAdoptionException(this.relativePath, this.reason);

  final String relativePath;
  final String reason;

  @override
  String toString() => 'SyncedRevisionAdoptionException: $relativePath: $reason';
}
