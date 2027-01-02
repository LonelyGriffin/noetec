// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/user_device_harness.dart';

void main() {
  tearDown(disposeUserDeviceHarnesses);

  test('signed registry fixtures use v:dev and exact unsigned-map reconstructions', () async {
    final (h, result) = await buildOnboardedHarness();

    final users = await h.registry.loadUserRegistry();
    final devices = await h.registry.loadDeviceRegistry(result.owner.userId);
    expect(users, isNotNull);
    expect(devices, isNotNull);

    final userRegistry = users!;
    final deviceRegistry = devices!;
    final userWire = userRegistry.toWireMap();
    final deviceWire = deviceRegistry.toWireMap();
    for (final wire in [userWire, deviceWire]) {
      expect(wire['v'], 'dev');
      expect(wire.containsKey('version'), isFalse);
    }
    final expectedUnsignedUsers = Map<String, dynamic>.of(userWire)..remove('signature');
    final expectedUnsignedDevices = Map<String, dynamic>.of(deviceWire)..remove('signature');
    expect(canonicalJson.encode(userRegistry.toUnsignedWireMap()), canonicalJson.encode(expectedUnsignedUsers));
    expect(canonicalJson.encode(deviceRegistry.toUnsignedWireMap()), canonicalJson.encode(expectedUnsignedDevices));

    final decodedUsers = UserRegistry.fromWireMap(userWire);
    decodedUsers.validate();
    expect(decodedUsers.toWireMap(), userWire);
    final decodedDevices = DeviceRegistry.fromWireMap(deviceWire);
    decodedDevices.validate();
    expect(decodedDevices.toWireMap(), deviceWire);

    final root = h.vault.currentVault.value!.rootPath;
    final usersWire = jsonDecode(h.fs.files[p.join(root, '.sync', 'users.json')]!) as Map<String, dynamic>;
    final devicesWire = jsonDecode(h.fs.files[p.join(root, '.sync', 'devices', '${result.owner.userId}.json')]!) as Map<String, dynamic>;
    expect(usersWire['v'], 'dev');
    expect(devicesWire['v'], 'dev');
    expect(usersWire.containsKey('version'), isFalse);
    expect(devicesWire.containsKey('version'), isFalse);
  });

  test('numeric and removed registry markers are invalid without source modification', () async {
    final (h, result) = await buildOnboardedHarness();
    final root = h.vault.currentVault.value!.rootPath;
    final usersPath = p.join(root, '.sync', 'users.json');
    final devicesPath = p.join(root, '.sync', 'devices', '${result.owner.userId}.json');
    final originalUsers = h.fs.files[usersPath]!;
    final originalDevices = h.fs.files[devicesPath]!;

    for (final marker in <Object?>[1, 2, 3, '2', null]) {
      final users = (jsonDecode(originalUsers) as Map<String, dynamic>)..['v'] = marker;
      final devices = (jsonDecode(originalDevices) as Map<String, dynamic>)..['v'] = marker;
      h.fs.files[usersPath] = jsonEncode(users);
      h.fs.files[devicesPath] = jsonEncode(devices);

      expect(await h.registry.loadUserRegistry(), isNull, reason: 'users marker: $marker');
      expect(await h.registry.loadDeviceRegistry(result.owner.userId), isNull, reason: 'devices marker: $marker');
      expect(h.fs.files[usersPath], jsonEncode(users));
      expect(h.fs.files[devicesPath], jsonEncode(devices));
    }

    final numericUsers = (jsonDecode(originalUsers) as Map<String, dynamic>)
      ..remove('v')
      ..['version'] = 2;
    final numericDevices = (jsonDecode(originalDevices) as Map<String, dynamic>)
      ..remove('v')
      ..['version'] = 2;
    h.fs.files[usersPath] = jsonEncode(numericUsers);
    h.fs.files[devicesPath] = jsonEncode(numericDevices);
    expect(await h.registry.loadUserRegistry(), isNull);
    expect(await h.registry.loadDeviceRegistry(result.owner.userId), isNull);
    expect(h.fs.files[usersPath], jsonEncode(numericUsers));
    expect(h.fs.files[devicesPath], jsonEncode(numericDevices));
  });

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
