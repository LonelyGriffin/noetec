// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:noetec/entity/page/block/block.dart';
import 'package:noetec/entity/page/block/text/text.dart';
import 'package:noetec/entity/page/block/text/text_segment.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/entity/page/schema/inline_value.dart';
import 'package:noetec/entity/page/schema/materialized_page.dart';
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/page_system/page_action_dispatcher.dart';
import 'package:noetec/systems/page_system/page_clipboard_subsystem.dart';
import 'package:noetec/systems/page_system/page_editing_subsystem.dart';
import 'package:noetec/systems/page_system/page_selection_subsystem.dart';
import 'package:noetec/systems/storage_engine/materialized_page_source.dart';
import 'package:noetec/systems/vault/closing_event.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

final class SessionState {
  final List<String> openPageIds;
  final String? activePageId;

  const SessionState({required this.openPageIds, this.activePageId});

  Map<String, dynamic> toJson() => {'open_page_ids': openPageIds, 'active_page_id': activePageId};

  factory SessionState.fromJson(Map<String, dynamic> json) =>
      SessionState(openPageIds: (json['open_page_ids'] as List).cast<String>(), activePageId: json['active_page_id'] as String?);
}

class PageSystem {
  final Logger _log = Logger('PageSystem');

  final Map<String, PageEntity> openPages = {};
  final ValueNotifier<String?> activePageId = ValueNotifier(null);
  final ValueNotifier<int> openPagesVersion = ValueNotifier(0);

  final IIdService _idService;
  final IFileSystemService _fileSystem;
  final VaultSystem _vaultSystem;
  final Future<void> Function()? storageReady;
  final MaterializedPageSource Function()? pageSource;

  final PageActionDispatcher actionDispatcher = PageActionDispatcher();
  String? _vaultRootPath;

  final _pageOpenedController = StreamController<String>.broadcast(sync: true);
  Stream<String> get pageOpened => _pageOpenedController.stream;

  final _pageClosedController = StreamController<String>.broadcast(sync: true);
  Stream<String> get pageClosed => _pageClosedController.stream;

  final _pageCreatedController = StreamController<String>.broadcast(sync: true);
  Stream<String> get pageCreated => _pageCreatedController.stream;

  Future<void> Function(String pageId)? pageRecoveryHandler;

  late final PageEditingSubsystem editing;
  late final PageSelectionSubsystem selection;
  late final PageClipboardSubsystem clipboard;

  StreamSubscription<ClosingEvent>? _closingSubscription;
  StreamSubscription<VaultEntity>? _vaultCreatedSubscription;

  int _vaultGeneration = 0;
  bool _disposed = false;
  final Map<String, _PendingPageLoad> _inFlightLoads = {};
  Future<void>? _sessionInitFuture;

  Future<void>? _sessionWriter;
  SessionState? _pendingSession;
  String? _pendingSessionRoot;
  int _pendingSessionGeneration = 0;

  PageSystem(this._idService, this._fileSystem, this._vaultSystem, {this.storageReady, this.pageSource}) {
    editing = PageEditingSubsystem(this, _idService, actionDispatcher);
    selection = PageSelectionSubsystem(this);
    clipboard = PageClipboardSubsystem(this, _idService);
    _closingSubscription = _vaultSystem.closing.listen(_onClosing);
    _vaultSystem.currentVault.addListener(_onVaultChanged);
    _vaultCreatedSubscription = _vaultSystem.vaultCreated.listen(_onVaultCreated);
  }

  bool _isStale(int generation, String? rootPath) => _disposed || generation != _vaultGeneration || rootPath != _vaultRootPath;

  void _onVaultChanged() {
    final vault = _vaultSystem.currentVault.value;
    _vaultGeneration++;
    if (vault != null) {
      _vaultRootPath = vault.rootPath;
      _sessionInitFuture = restoreSession();
    } else {
      clearAllPages();
      _vaultRootPath = null;
      _sessionInitFuture = null;
    }
  }

  Future<void> _onVaultCreated(VaultEntity vault) async {
    final generation = _vaultGeneration;
    final pendingRestore = _sessionInitFuture;
    if (pendingRestore != null) await pendingRestore;
    if (_isStale(generation, vault.rootPath) || !identical(_vaultSystem.currentVault.value, vault)) return;
    await initializeForNewVault();
  }

  Future<void> initializeForNewVault() async {
    final generation = _vaultGeneration;
    final rootPath = _vaultRootPath;
    try {
      final ready = storageReady;
      if (ready != null) await ready();
      final source = pageSource;
      if (rootPath == null || source == null || _isStale(generation, rootPath)) return;
      String? welcomeId;
      for (final page in source().listPages()) {
        if (page.rootProps['title'] == 'welcome') {
          welcomeId = page.pageId;
          break;
        }
      }
      if (welcomeId == null || _isStale(generation, rootPath)) return;
      final page = await loadPage(welcomeId);
      if (_isStale(generation, rootPath)) return;
      _pageCreatedController.add(page.id);
      await saveSession();
    } on Object catch (error, stackTrace) {
      _log.warning('could not open the welcome page', error, stackTrace);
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

  Future<String> adoptSyncedRevision(String pageId) async {
    final generation = _vaultGeneration;
    final page = openPages[pageId];
    if (page == null) {
      throw SyncedRevisionAdoptionException(pageId, 'the page is not open');
    }
    final source = pageSource;
    if (source == null) {
      throw SyncedRevisionAdoptionException(pageId, 'no storage page source is configured');
    }
    final materialized = source().readPage(pageId);
    if (materialized == null) {
      throw SyncedRevisionAdoptionException(pageId, 'the page is absent from verified state');
    }
    final refreshed = _buildPageEntity(materialized);
    if (_disposed || generation != _vaultGeneration || !identical(openPages[pageId], page)) {
      refreshed.dispose();
      return pageId;
    }
    page.dispose();
    openPages[pageId] = refreshed;
    openPagesVersion.value++;
    return pageId;
  }

  void setActivePage(String pageId) {
    activePageId.value = pageId;
    _saveSessionInBackground();
  }

  Future<PageEntity> loadPage(String pageId) => _loadOrGet(pageId, _vaultGeneration, _vaultRootPath, persistSession: true);

  Future<PageEntity> _loadOrGet(String pageId, int generation, String? rootPath, {required bool persistSession}) async {
    final inFlight = _inFlightLoads[pageId];
    if (inFlight != null && inFlight.generation == generation) {
      if (persistSession) inFlight.persistSession = true;
      final page = await inFlight.future;
      if (!_isStale(generation, rootPath) && identical(openPages[pageId], page) && activePageId.value != pageId) {
        activePageId.value = pageId;
        if (persistSession) await _saveSessionLogged();
      }
      return page;
    }

    final existing = openPages[pageId];
    if (existing != null) {
      if (!_isStale(generation, rootPath) && activePageId.value != pageId) {
        activePageId.value = pageId;
        if (persistSession) _saveSessionInBackground();
      }
      return existing;
    }

    final pending = _PendingPageLoad(generation: generation, persistSession: persistSession);
    late final Future<PageEntity> future;
    future = _loadPageNow(pageId, generation, rootPath, pending).whenComplete(() {
      if (identical(_inFlightLoads[pageId]?.future, future)) {
        _inFlightLoads.remove(pageId);
      }
    });
    pending.future = future;
    _inFlightLoads[pageId] = pending;
    return future;
  }

  Future<PageEntity> _loadPageNow(String pageId, int generation, String? rootPath, _PendingPageLoad pending) async {
    final ready = storageReady;
    if (ready != null) await ready();
    if (_isStale(generation, rootPath)) {
      throw PageLoadException(pageId, 'the vault changed while the page was loading');
    }
    final source = pageSource;
    if (source == null) throw PageLoadException(pageId, 'no storage page source is configured');
    final materialized = source().readPage(pageId);
    if (materialized == null) throw PageLoadException(pageId, 'the page is absent from verified state');
    if (_isStale(generation, rootPath)) {
      throw PageLoadException(pageId, 'the vault changed while the page was loading');
    }

    final page = _buildPageEntity(materialized);
    // Recovery replays the durable branch through openPages[pageId]; UI
    // publication (activePageId, openPagesVersion, pageOpened) waits until it
    // succeeds so a failed recovery never leaves or exposes a partial page.
    openPages[page.id] = page;
    try {
      final recovery = pageRecoveryHandler;
      if (recovery != null) await recovery(page.id);
      if (_isStale(generation, rootPath) || !identical(openPages[page.id], page)) {
        throw PageLoadException(pageId, 'the vault changed during recovery');
      }
    } on Object {
      if (identical(openPages[page.id], page)) {
        openPages.remove(page.id);
        page.dispose();
      }
      rethrow;
    }

    activePageId.value = page.id;
    openPagesVersion.value++;
    _pageOpenedController.add(page.id);
    if (pending.persistSession) await _saveSessionLogged();
    return page;
  }

  PageEntity _buildPageEntity(MaterializedPage materialized) {
    final page = PageEntity(id: materialized.pageId, rootProps: Map.of(materialized.rootProps));
    final byId = <String, PageBlock>{for (final block in materialized.blocks) block.id: block};
    final entityById = <String, BlockEntity>{};
    final childrenByParent = <String, List<PageBlock>>{};
    for (final block in materialized.blocks) {
      final parentId = block.parentId;
      if (parentId != null && byId.containsKey(parentId)) {
        (childrenByParent[parentId] ??= []).add(block);
      }
    }

    BlockEntity build(PageBlock block) {
      final existing = entityById[block.id];
      if (existing != null) return existing;
      final mappedSegments = [
        for (final inline in block.segments ?? const <InlineValue>[])
          TextSegment(text: inline.fields['text'] as String? ?? '', extraFields: <String, dynamic>{'type': inline.type, ...inline.fields}..remove('text')),
      ];
      final entity = TextBlockEntity(
        id: block.id,
        parentId: block.parentId,
        segments: mappedSegments.isEmpty ? const [TextSegment(text: '')] : mappedSegments,
        props: block.props == null ? null : Map.of(block.props!),
        wireType: block.type,
        hasContent: block.segments != null,
      );
      entityById[block.id] = entity;
      for (final child in childrenByParent[block.id] ?? const <PageBlock>[]) {
        entity.children.add(build(child));
      }
      return entity;
    }

    for (final block in materialized.blocks) {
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
      page.dispose();
      _pageClosedController.add(pageId);
      openPagesVersion.value++;
    }
    if (activePageId.value == pageId) {
      activePageId.value = openPages.keys.isEmpty ? null : openPages.keys.first;
    }
    _saveSessionInBackground();
  }

  void clearAllPages() {
    for (final page in openPages.values) {
      page.dispose();
    }
    openPages.clear();
    activePageId.value = null;
    openPagesVersion.value++;
  }

  static const _sessionFile = 'session.json';

  Future<void> saveSession() {
    final rootPath = _vaultRootPath;
    if (rootPath == null || _disposed) return Future.value();
    _pendingSession = SessionState(openPageIds: openPages.keys.toList(), activePageId: activePageId.value);
    _pendingSessionRoot = rootPath;
    _pendingSessionGeneration = _vaultGeneration;
    final activeWriter = _sessionWriter;
    if (activeWriter != null) return activeWriter;

    final writer = _drainSessionWrites();
    _sessionWriter = writer;
    unawaited(writer.then((_) => _clearSessionWriter(writer), onError: (Object _, StackTrace _) => _clearSessionWriter(writer)));
    return writer;
  }

  void _clearSessionWriter(Future<void> writer) {
    if (identical(_sessionWriter, writer)) _sessionWriter = null;
  }

  void _saveSessionInBackground() {
    unawaited(_saveSessionLogged());
  }

  Future<void> _saveSessionLogged() async {
    try {
      await saveSession();
    } on Object catch (error, stackTrace) {
      _log.warning('Failed to save session', error, stackTrace);
    }
  }

  Future<void> _drainSessionWrites() async {
    while (_pendingSession != null) {
      final state = _pendingSession!;
      final rootPath = _pendingSessionRoot!;
      final generation = _pendingSessionGeneration;
      _pendingSession = null;
      if (_isStale(generation, rootPath)) continue;

      final target = p.join(rootPath, '.noetec', _sessionFile);
      final tmp = '$target.tmp';
      await _fileSystem.writeFile(tmp, jsonEncode(state.toJson()));
      if (_isStale(generation, rootPath)) {
        try {
          await _fileSystem.deleteFile(tmp);
        } on Object catch (error) {
          _log.warning('Failed to remove stale session temp file $tmp', error);
        }
        continue;
      }
      await _fileSystem.renameFileOrDirectory(tmp, target);
    }
  }

  Future<void> restoreSession() async {
    final rootPath = _vaultRootPath;
    final generation = _vaultGeneration;
    if (rootPath == null || _disposed) return;
    try {
      final ready = storageReady;
      if (ready != null) await ready();
      if (_isStale(generation, rootPath)) return;
      final filePath = p.join(rootPath, '.noetec', _sessionFile);
      if (!await _fileSystem.fileExists(filePath) || _isStale(generation, rootPath)) return;
      final raw = await _fileSystem.readFile(filePath);
      if (_isStale(generation, rootPath)) return;
      final state = SessionState.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      final active = state.activePageId;
      final requestedIds = <String>[...state.openPageIds, if (active != null && !state.openPageIds.contains(active)) active];
      var pruned = false;
      for (final pageId in requestedIds) {
        if (_isStale(generation, rootPath)) return;
        try {
          await _loadOrGet(pageId, generation, rootPath, persistSession: false);
        } on Object catch (error) {
          if (_isStale(generation, rootPath)) return;
          pruned = true;
          _log.warning('restoreSession could not reopen "$pageId": $error');
        }
      }
      if (_isStale(generation, rootPath)) return;
      if (active != null && openPages.containsKey(active)) {
        activePageId.value = active;
      }
      if (pruned) _saveSessionInBackground();
    } on Object catch (error, stackTrace) {
      if (!_isStale(generation, rootPath)) {
        _log.warning('restoreSession could not read the session file', error, stackTrace);
      }
    }
  }

  void dispose() {
    _disposed = true;
    _vaultGeneration++;
    _closingSubscription?.cancel();
    _vaultCreatedSubscription?.cancel();
    _vaultSystem.currentVault.removeListener(_onVaultChanged);
    _pageOpenedController.close();
    _pageClosedController.close();
    _pageCreatedController.close();
    clearAllPages();
    activePageId.dispose();
    openPagesVersion.dispose();
  }
}

final class _PendingPageLoad {
  _PendingPageLoad({required this.generation, required this.persistSession});

  final int generation;
  bool persistSession;
  late final Future<PageEntity> future;
}

class PageLoadException implements Exception {
  PageLoadException(this.pageId, this.reason);

  final String pageId;
  final String reason;

  @override
  String toString() => 'PageLoadException: $pageId: $reason';
}

class SyncedRevisionAdoptionException implements Exception {
  SyncedRevisionAdoptionException(this.pageId, this.reason);

  final String pageId;
  final String reason;

  @override
  String toString() => 'SyncedRevisionAdoptionException: $pageId: $reason';
}
