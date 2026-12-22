// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/systems/index_system/index_models.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_area_watcher.dart';

abstract interface class StorageVaultLifecycle {
  Stream<VaultEntity> get vaultCreated;
  VaultEntity? get openVault;
  void addVaultListener(void Function() listener);
  void removeVaultListener(void Function() listener);
}

abstract interface class StorageIndex {
  bool get isBound;
  Future<void> get ready;
  String? get storageIndexError;
  Stream<SyncFileEvent> get syncAreaEvents;
  Future<void> openForVault(String vaultRoot);
  Future<List<IndexStreamPosition>> positions();
  Future<MergeState?> loadMergeStateCache();
  Future<IndexRebuildSummary> rebuildFromState(MergeState state, {List<IndexSegment> segments = const [], Set<String> availableBlobs = const {}});
  Future<IndexRebuildSummary> applyTransactions({
    required MergeState state,
    required List<SyncTransaction> applied,
    List<IndexSegment> segments = const [],
    Set<String> availableBlobs = const {},
    List<IndexStreamPosition> positions = const [],
  });
  Future<void> savePositions(List<IndexStreamPosition> positions);
}

abstract interface class StorageClock {
  Hlc now();
}

final class FixedVaultLifecycle implements StorageVaultLifecycle {
  FixedVaultLifecycle(this.openVault);

  @override
  final VaultEntity openVault;

  @override
  Stream<VaultEntity> get vaultCreated => const Stream<VaultEntity>.empty();

  @override
  void addVaultListener(void Function() listener) {}

  @override
  void removeVaultListener(void Function() listener) {}
}
