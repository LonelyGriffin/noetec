// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_record.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

/// Bounded pump-until for integration tests (they run in timing-sensitive
/// environments): poll [condition] with short pumps instead of fixing a
/// debounce or save duration, and fail after [timeout].
///
/// The 50 ms poll step is only a scheduler quantum, not a timing contract.
Future<void> pumpUntil(WidgetTester tester, bool Function() condition, {Duration timeout = const Duration(seconds: 30), required String what}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw StateError('pumpUntil timed out waiting for: $what');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pumpAndSettle();
}

/// Waits (bounded) for the async vault-create command to open the vault at
/// [expectedPath] (router -> `/editor`), AND for the storage runtime to
/// finish binding (writer state, journal rebuild, welcome page) — a
/// "vault is open" in the sync v3 pipeline means its storage is ready.
///
/// [expectedPath] is a native filesystem path; matching uses [p.equals] so a
/// stale open vault (any vault) does not satisfy the wait.
Future<void> pumpUntilVaultOpen(WidgetTester tester, {required String expectedPath}) async {
  await pumpUntil(tester, () {
    final vault = GetIt.instance<VaultSystem>().currentVault.value;
    if (vault == null || !p.equals(vault.rootPath, expectedPath)) return false;
    final sync = GetIt.instance<VaultRuntimeAdapter>();
    return sync.status.value == VaultRuntimeStatus.ready;
  }, what: 'vault to open at $expectedPath with storage ready');
}

/// The currently persisted branch WAL record of the active (or [pageId]) page,
/// if any. Capture this before a subsequent edit and pass it as
/// [pumpUntilBranchDurable.previousRecord].
BranchWalRecord? currentBranchRecord([String? pageId]) {
  final targetPageId = pageId ?? GetIt.instance<PageSystem>().activePageId.value!;
  return GetIt.instance<VaultRuntimeAdapter>().restoredBranches[targetPageId];
}

/// Waits until the active (or [pageId]) page is marked dirty AND its
/// unsaved branch has been flushed from the editor debounce into the
/// durable branch WAL (`restoredBranches`), so a subsequent restart or save
/// observes the edit without relying on a fixed wall-clock delay.
///
/// Pass [previousRecord] (captured via [currentBranchRecord] before an edit
/// on a page that already had a WAL record, e.g. after a restart) so the wait
/// does not complete on the stale record.
Future<void> pumpUntilBranchDurable(WidgetTester tester, {String? pageId, BranchWalRecord? previousRecord}) async {
  final targetPageId = pageId ?? GetIt.instance<PageSystem>().activePageId.value!;
  await pumpUntil(tester, () {
    final isDirty = GetIt.instance<PersistenceSystem>().saveStateOf(targetPageId).value.state == PageSaveState.dirty;
    final record = GetIt.instance<VaultRuntimeAdapter>().restoredBranches[targetPageId];
    return isDirty && record != null && !identical(record, previousRecord);
  }, what: 'page $targetPageId to be dirty with a new durable branch WAL');
}

/// Sync predicate for filesystem waits: `false` while [path] is absent or
/// unreadable (a concurrent writer may hold it mid-flush). Pair with
/// [pumpUntil] waits for asynchronous UI and persistence side effects.
bool fileContentContains(String path, Pattern pattern) {
  try {
    return File(path).readAsStringSync().contains(pattern);
  } on FileSystemException {
    return false;
  }
}
