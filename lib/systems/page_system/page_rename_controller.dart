// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:command_it/command_it.dart';
import 'package:noetec/systems/page_system/page_catalog_service.dart';
import 'package:noetec/systems/vault/vault_system.dart';

enum _RenamePhase { idle, editing, committing }

final class PageRenameController {
  PageRenameController(this._catalogService, this._vaultSystem) {
    _vaultSystem.currentVault.addListener(_onVaultChanged);
  }

  final PageCatalogService _catalogService;
  final VaultSystem _vaultSystem;
  final CustomValueNotifier<String?> activePageId = CustomValueNotifier<String?>(null);

  _RenamePhase _phase = _RenamePhase.idle;
  String? _target;

  late final beginCommand = Command.createAsyncNoResult<String>(_begin, debugName: 'renameBegin');
  late final confirmCommand = Command.createAsyncNoResult<String>(_confirm, debugName: 'renameConfirm');
  late final cancelCommand = Command.createAsyncNoParamNoResult(_cancel, debugName: 'renameCancel');

  Future<void> _begin(String pageId) async {
    if (_phase == _RenamePhase.committing) return;
    _target = pageId;
    _phase = _RenamePhase.editing;
    activePageId.value = pageId;
  }

  Future<void> _cancel() async {
    if (_phase == _RenamePhase.committing) return;
    _close();
  }

  Future<void> _confirm(String newName) async {
    if (_phase != _RenamePhase.editing) return;
    final name = newName.trim();
    final target = _target;
    if (name.isEmpty || target == null || _vaultSystem.currentVault.value == null) {
      _close();
      return;
    }
    _phase = _RenamePhase.committing;
    try {
      await _catalogService.renamePage(target, name);
    } finally {
      _close();
    }
  }

  void _onVaultChanged() {
    if (_phase == _RenamePhase.committing) return;
    _close();
  }

  void _close() {
    _phase = _RenamePhase.idle;
    _target = null;
    activePageId.value = null;
  }

  void dispose() {
    _vaultSystem.currentVault.removeListener(_onVaultChanged);
    beginCommand.dispose();
    confirmCommand.dispose();
    cancelCommand.dispose();
    activePageId.dispose();
  }
}
