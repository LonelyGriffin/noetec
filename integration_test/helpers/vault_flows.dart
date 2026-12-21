// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:path/path.dart' as p;

import 'pump_until.dart';
import 'widget_finders.dart';

/// Creates a vault named [vaultName] inside [parentDir] through the real UI
/// and waits (bounded, via [pumpUntilVaultOpen]) for the async create command
/// to open it. Returns the vault's native filesystem path.
Future<String> createVaultViaUi(WidgetTester tester, {required String vaultName, required String parentDir}) async {
  final sync = GetIt.instance<VaultRuntimeAdapter>();
  sync.vaultCreatedOverride = (_) => true;
  try {
    await tester.tap(findCreateVaultButton());
    await tester.pumpAndSettle();
    await tester.enterText(findVaultNameField(), vaultName);
    await tester.tap(findDialogCreateButton());
    await pumpUntilVaultOpen(tester, expectedPath: p.join(parentDir, vaultName));
    await pumpUntil(tester, () => findTabWithTitle('welcome').evaluate().isNotEmpty, what: 'welcome tab after vault creation');
    return p.join(parentDir, vaultName);
  } finally {
    sync.vaultCreatedOverride = null;
  }
}
