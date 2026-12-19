// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'pump_until.dart';
import 'widget_finders.dart';

/// Creates a vault named [vaultName] inside [parentDir] through the real UI
/// and waits (bounded, via [pumpUntilVaultOpen]) for the async create command
/// to open it. Returns the vault's native filesystem path.
Future<String> createVaultViaUi(WidgetTester tester, {required String vaultName, required String parentDir}) async {
  await tester.tap(findCreateVaultButton());
  await tester.pumpAndSettle();
  await tester.enterText(findVaultNameField(), vaultName);
  await tester.tap(findDialogCreateButton());
  await pumpUntilVaultOpen(tester, expectedPath: p.join(parentDir, vaultName));
  return p.join(parentDir, vaultName);
}
