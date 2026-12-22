// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:listen_it/listen_it.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/vault/vault_system.dart';

final class PageCatalogEntry {
  final String pageId;
  final String name;

  const PageCatalogEntry({required this.pageId, required this.name});
}

class PageCatalogService {
  PageCatalogService(this._vaultSystem, this._pageSystem, this._sync) {
    _vaultSystem.currentVault.addListener(_onVaultChanged);
    _pageSystem.activePageId.addListener(_onActivePageChanged);
    _sync.pagesVersion.addListener(_onPagesChanged);
  }

  final VaultSystem _vaultSystem;
  final PageSystem _pageSystem;
  final VaultRuntimeAdapter _sync;
  final entries = ListNotifier<PageCatalogEntry>();
  final selectedPageId = ValueNotifier<String?>(null);

  void _onActivePageChanged() {
    selectedPageId.value = null;
  }

  void _onPagesChanged() {
    refreshCatalog();
  }

  void _onVaultChanged() {
    selectedPageId.value = null;
    if (_vaultSystem.currentVault.value == null) {
      entries.clear();
    } else {
      refreshCatalog();
    }
  }

  void refreshCatalog() {
    final pages = _sync.listPages().toList()..sort((a, b) => (a.rootProps['title'] as String? ?? '').compareTo(b.rootProps['title'] as String? ?? ''));
    entries
      ..clear()
      ..addAll([for (final page in pages) PageCatalogEntry(name: page.rootProps['title'] as String? ?? 'untitled', pageId: page.pageId)]);
  }

  Future<String> createPage() async {
    final created = await _sync.createPage();
    refreshCatalog();
    return created.pageId;
  }

  Future<String> renamePage(String pageId, String newTitle) async {
    await _sync.renamePage(pageId, newTitle);
    refreshCatalog();
    return pageId;
  }

  void dispose() {
    _sync.pagesVersion.removeListener(_onPagesChanged);
    _vaultSystem.currentVault.removeListener(_onVaultChanged);
    _pageSystem.activePageId.removeListener(_onActivePageChanged);
    selectedPageId.dispose();
    entries.dispose();
  }
}
