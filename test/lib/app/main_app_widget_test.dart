// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:noetec/app/main_app_widget.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:noetec/view/screens/welcome_screen/welcome_screen.dart';

import '../../helpers/test_fakes.dart';

void main() {
  test('saveOnLifecyclePause attempts both saveAll and saveSession when saveAll fails', () async {
    final calls = <String>[];
    final records = <LogRecord>[];
    final logger = Logger('test.lifecycle')..onRecord.listen(records.add);

    await saveOnLifecyclePause(
      saveAll: () async {
        calls.add('saveAll');
        throw StateError('journal write failed');
      },
      saveSession: () async {
        calls.add('saveSession');
      },
      logger: logger,
    );

    expect(calls, ['saveAll', 'saveSession']);
    expect(records, hasLength(1));
    expect(records.single.error, isA<StateError>());
  });

  test('saveOnLifecyclePause attempts both when saveSession fails', () async {
    final calls = <String>[];
    final logger = Logger('test.lifecycle');

    await saveOnLifecyclePause(
      saveAll: () async => calls.add('saveAll'),
      saveSession: () async {
        calls.add('saveSession');
        throw StateError('disk full');
      },
      logger: logger,
    );

    expect(calls, ['saveAll', 'saveSession']);
  });

  testWidgets('MainApp renders welcome without a vault and releases the router listener on dispose', (tester) async {
    await GetIt.instance.reset();
    addTearDown(GetIt.instance.reset);
    final vault = createTestVaultSystem();
    addTearDown(vault.dispose);
    GetIt.instance.registerSingleton<VaultSystem>(vault);

    await tester.pumpWidget(const MainApp());
    expect(find.byType(WelcomeScreen), findsOneWidget);
    expect(vault.currentVault.listenerCount, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(vault.currentVault.listenerCount, 0);
  });
}
