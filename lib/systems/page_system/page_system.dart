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
import 'package:noetec/entity/page/schema/page_block.dart';
import 'package:noetec/entity/page/schema/page_document.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/systems/page_system/page_action_dispatcher.dart';
import 'package:noetec/systems/page_system/page_clipboard_subsystem.dart';
import 'package:noetec/systems/page_system/page_editing_subsystem.dart';
import 'package:noetec/systems/page_system/page_selection_subsystem.dart';
import 'package:noetec/systems/storage_engine/page_source_port.dart';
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
  final StoragePageSource Function()? pageSource;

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

  PageSystem(this._idService, this._fileSystem, this._vaultSystem, {this.storageReady, this.pageSource}) {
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

  Future<void> initializeForNewVault() async {
    final ready = storageReady;
    if (ready != null) await ready();
    final source = pageSource;
    if (_vaultRootPath == null || source == null) return;
    try {
      String? welcomeId;
      for (final page in source().listPages()) {
        if (page.rootProps['title'] == 'welcome') {
          welcomeId = page.pageId;
          break;
        }
      }
      if (welcomeId == null) return;
      final page = await loadPage(welcomeId);
      _pageCreatedController.add(page.id);
      await saveSession();
    } on Object catch (error) {
      _log.warning('could not open the welcome page', error);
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
    final page = openPages[pageId];
    if (page == null) {
      throw SyncedRevisionAdoptionException(pageId, 'the page is not open');
    }
    final source = pageSource;
    if (source == null) {
      throw SyncedRevisionAdoptionException(pageId, 'no storage page source is configured');
    }
    final rebuilt = source().readPage(pageId);
    if (rebuilt == null) {
      throw SyncedRevisionAdoptionException(pageId, 'the page is absent from verified state');
    }
    final refreshed = _buildPageEntity(PageDocument(pageId: rebuilt.pageId, props: rebuilt.rootProps, blocks: rebuilt.blocks));
    page.dispose();
    openPages[pageId] = refreshed;
    openPagesVersion.value++;
    return pageId;
  }

  void setActivePage(String pageId) {
    activePageId.value = pageId;
    unawaited(saveSession());
  }

  Future<PageEntity> loadPage(String pageId) async {
    final existing = openPages[pageId];
    if (existing != null) {
      activePageId.value = pageId;
      await saveSession();
      return existing;
    }

    final ready = storageReady;
    if (ready != null) await ready();
    final source = pageSource;
    if (source == null) throw PageLoadException(pageId, 'no storage page source is configured');
    final rebuilt = source().readPage(pageId);
    if (rebuilt == null) throw PageLoadException(pageId, 'the page is absent from verified state');

    final document = PageDocument(pageId: rebuilt.pageId, props: rebuilt.rootProps, blocks: rebuilt.blocks);
    final page = _buildPageEntity(document);
    openPages[page.id] = page;
    activePageId.value = page.id;

    final recovery = pageRecoveryHandler;
    if (recovery != null) await recovery(page.id);

    _pageOpenedController.add(page.id);
    openPagesVersion.value++;
    await saveSession();
    return page;
  }

  PageEntity _buildPageEntity(PageDocument document) {
    final page = PageEntity(id: document.pageId, rootProps: document.props == null ? {} : Map.of(document.props!));
    final byId = <String, PageBlock>{for (final block in document.blocks) block.id: block};
    final entityById = <String, BlockEntity>{};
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
    activePageId.value = null;
    openPagesVersion.value++;
  }

  static const _sessionFile = 'session.json';

  Future<void> saveSession() async {
    if (_vaultRootPath == null) return;
    final state = SessionState(openPageIds: openPages.keys.toList(), activePageId: activePageId.value);
    await _fileSystem.writeFile(p.join(_vaultRootPath!, '.noetec', _sessionFile), jsonEncode(state.toJson()));
  }

  Future<void> restoreSession() async {
    if (_vaultRootPath == null) return;
    final ready = storageReady;
    if (ready != null) await ready();
    final filePath = p.join(_vaultRootPath!, '.noetec', _sessionFile);
    if (!await _fileSystem.fileExists(filePath)) return;
    try {
      final raw = await _fileSystem.readFile(filePath);
      final state = SessionState.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      for (final pageId in state.openPageIds) {
        try {
          await loadPage(pageId);
        } catch (error) {
          _log.warning('restoreSession could not reopen "$pageId": $error');
        }
      }
      if (state.activePageId != null) {
        try {
          await loadPage(state.activePageId!);
        } catch (error) {
          _log.warning('restoreSession could not reopen "${state.activePageId}": $error');
        }
      }
    } catch (error) {
      _log.warning('restoreSession could not read the session file: $error');
    }
  }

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
