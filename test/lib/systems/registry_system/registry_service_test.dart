// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';

import '../../../helpers/user_device_harness.dart';

void main() {
  tearDown(disposeUserDeviceHarnesses);

  test('dispose removes the vault listener so later vault switches leave user state alone', () async {
    final (h, _) = await buildOnboardedHarness();
    expect(h.userService.currentIdentity, isNotNull);
    final listenersBefore = h.vault.currentVault.listenerCount;

    h.registry.dispose();
    h.registry.dispose();

    expect(h.vault.currentVault.listenerCount, listenersBefore - 1);
    h.vault.currentVault.value = null;
    expect(h.userService.currentIdentity, isNotNull);
    expect(h.controller.state.value, isNull);
  });
}
