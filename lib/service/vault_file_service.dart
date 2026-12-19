// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// The pages panel facade over the block-centric JSON v4 projections
// (STORAGE_REDESIGN_PLAN.md этап 7). The tree lists ONLY strict page v4
// projections (`<safeTitle>.<pageId>.noetec.json`); the title is display
// metadata parsed from the file name, the page ID is the identity. Page
// creation and rename are journal transactions through the storage runtime —
// this service never writes authoritative content itself.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:listen_it/listen_it.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/page_v4_file_name.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_system.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

sealed class PageFileNode {
  const PageFileNode();
  String get name;
}

final class PageFileFolder extends PageFileNode {
  @override
  final String name;
  final List<PageFileNode> children;

  const PageFileFolder({required this.name, this.children = const []});
}

final class PageFileItem extends PageFileNode {
  @override
  final String name;
  final String relativePath;
  final String pageId;
  final DateTime? modified;

  const PageFileItem({required this.name, required this.relativePath, required this.pageId, this.modified});
}

class VaultFileService {
  VaultFileService(this._fileSystem, this._vaultSystem, this._pageSystem, this._sync) {
    _vaultSystem.currentVault.addListener(_onVaultChanged);
    _pageSystem.activePageId.addListener(_onActivePageChanged);
    _sync.projectionsVersion.addListener(_onProjectionsChanged);
  }

  final IFileSystemService _fileSystem;
  final VaultSystem _vaultSystem;
  final PageSystem _pageSystem;
  final SyncV3System _sync;
  final fileTree = ListNotifier<PageFileNode>();
  final selectedPagePath = ValueNotifier<String?>(null);

  void _onActivePageChanged() {
    selectedPagePath.value = null;
  }

  void _onProjectionsChanged() {
    final vault = _vaultSystem.currentVault.value;
    if (vault != null) {
      unawaited(scanFileTree(vault.rootPath));
    }
  }

  void _onVaultChanged() {
    final vault = _vaultSystem.currentVault.value;
    if (vault != null) {
      selectedPagePath.value = null;
      unawaited(scanFileTree(vault.rootPath));
    } else {
      fileTree.clear();
      selectedPagePath.value = null;
    }
  }

  Future<void> scanFileTree(String vaultRootPath) async {
    final pagesDir = p.join(vaultRootPath, 'pages');
    final nodes = await _scanDirectory(pagesDir, vaultRootPath);
    fileTree
      ..clear()
      ..addAll(nodes);
  }

  Future<List<PageFileNode>> _scanDirectory(String directoryPath, String rootPath) async {
    if (!await _fileSystem.directoryExists(directoryPath)) return [];

    final entries = await _fileSystem.listDirectory(directoryPath);
    final children = <PageFileNode>[];

    for (final entry in entries) {
      if (entry.name.startsWith('.')) continue;

      if (entry.isDirectory) {
        final subChildren = await _scanDirectory(entry.path, rootPath);
        children.add(PageFileFolder(name: entry.name, children: subChildren));
      } else {
        final parsed = PageV4FileName.parse(entry.name);
        if (parsed == null) continue;
        children.add(PageFileItem(name: parsed.title, relativePath: p.posix.join('pages', entry.name), pageId: parsed.pageId, modified: entry.lastModified));
      }
    }

    children.sort((a, b) {
      if (a is PageFileFolder && b is PageFileItem) return -1;
      if (a is PageFileItem && b is PageFileFolder) return 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    return children;
  }

  /// Creates a new page through the journal (signed transaction) and returns
  /// its canonical document path.
  Future<String> createPage(String vaultRootPath, {String? title}) async {
    final created = await _sync.createPage(title: title);
    await scanFileTree(vaultRootPath);
    return created.relativePath;
  }

  /// Renames a page: the title is a versioned root-block property committed
  /// as its own transaction; the projection file follows the canonical name.
  Future<String> renamePage(String vaultRootPath, String oldRelativePath, String newTitle) async {
    // Canonical document paths are slash-separated on every platform;
    // package:path handles both separators at the filesystem boundary.
    final parsed = PageV4FileName.parse(p.basename(oldRelativePath));
    if (parsed == null) {
      throw FormatException('not a page v4 projection: $oldRelativePath');
    }
    final finalName = newTitle.trim();
    if (finalName.isEmpty) return oldRelativePath;

    final newPath = await _sync.renamePage(parsed.pageId, finalName);
    await scanFileTree(vaultRootPath);
    return newPath;
  }

  void dispose() {
    _sync.projectionsVersion.removeListener(_onProjectionsChanged);
    _vaultSystem.currentVault.removeListener(_onVaultChanged);
    _pageSystem.activePageId.removeListener(_onActivePageChanged);
    selectedPagePath.dispose();
    fileTree.dispose();
  }
}
