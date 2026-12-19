// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:bip39/bip39.dart' as bip39;
import 'package:command_it/command_it.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';

import '../../../helpers/security_fixtures.dart';
import '../../../helpers/user_device_harness.dart';

/// User-facing controller behavior that remains valid for sync-security-v3:
/// refresh, rename, revoke, recovery-secret display, vault-close reset, and
/// authorized restore. Device revocation is not independent user-key
/// revocation, and a bare public key never authorizes participation.

/// Runs [start] and swallows any error the command rethrows. The failure is
/// observed via the command's [Command.errors] notifier (asserted by the
/// caller), not the thrown exception.
///
/// [`Command.runAsync`] rethrows on an error (it completes its future with
/// the error after routing it through the error filter), so a bare `await`
/// would fail the test. The side effects (state, error) are what we assert on.
Future<void> runSwallow(Future<void> Function() start) async {
  try {
    await start();
  } catch (_) {
    // Expected for the error paths under test; the command surfaces the error
    // on its `errors` notifier, which the assertion below the call checks.
  }
}

/// Waits until [command] has recorded an error on its [Command.errors]
/// notifier. The notifier is populated by a deferred `listen_it` listener, so
/// it may not be set the instant `runAsync` rethrows; poll for it.
Future<void> settleErrors(Command command) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (command.errors.value == null && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  setUp(() {
    // The default error filter routes errors to the global handler when there
    // is no local listener. Register a no-op so erroring commands don't
    // surface an unhandled "no global handler" assertion in tests.
    Command.globalExceptionHandler = (_, _) {};
  });

  tearDown(disposeUserDeviceHarnesses);

  group('refreshCommand —', () {
    test('loads operator, device, users and devices from an onboarded vault', () async {
      final (h, result) = await buildOnboardedHarness();

      await h.controller.refreshCommand.runAsync();

      final snapshot = h.controller.state.value;
      expect(snapshot, isNotNull);
      expect(snapshot!.operator?.userId, result.owner.userId);
      expect(snapshot.operator?.name, 'Owner');
      expect(snapshot.device?.uuid, result.device.uuid);
      expect(snapshot.users?.ownerUserId, result.owner.userId);
      expect(snapshot.users?.users, hasLength(1));
      expect(snapshot.devices?.devices, hasLength(1));
      expect(snapshot.devices?.devices.single.deviceId, result.device.uuid);
    });

    test('is a no-op (state stays null) when no vault is open', () async {
      final h = await buildUserDeviceHarness();
      h.vault.currentVault.value = null; // close the vault

      await h.controller.refreshCommand.runAsync();

      expect(h.controller.state.value, isNull);
      expect(h.controller.refreshCommand.errors.value, isNull);
    });
  });

  group('isOperatorOwner —', () {
    test('is true for the owner of users.json', () async {
      final (h, _) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();
      expect(h.controller.isOperatorOwner, isTrue);
    });
  });

  group('vault creation establishes the owner (§2, §3.1) —', () {
    test('owner record key equals the locally trusted owner key and is active (§5)', () async {
      final (h, result) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      final users = h.controller.state.value!.users!;
      expect(users.ownerUserId, result.owner.userId);
      final ownerRecord = users.usersById[result.owner.userId]!;
      // §5: the owner record MUST exist, its userId MUST equal owner_user_id,
      // and its publicKey MUST equal the locally trusted owner key.
      expect(ownerRecord.publicKey, result.owner.publicKey);
      expect(ownerRecord.isRemoved, isFalse);
    });

    test('initial device is active in the owner device registry (§3.1, §7)', () async {
      final (h, result) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      final devices = h.controller.state.value!.devices!;
      // §3.1: a device MUST be active in the accepted device registry before
      // its entries are accepted.
      expect(devices.userId, result.owner.userId);
      expect(devices.devices, hasLength(1));
      final device = devices.devicesById[result.device.uuid]!;
      expect(device.isRemoved, isFalse);
    });
  });

  group('revokeUserCommand —', () {
    test('tombstones a member', () async {
      final (h, _) = await buildOnboardedHarness();
      final memberId = canonicalUuid(0x1001);
      await h.registry.addUser(userId: memberId, name: 'Alice', publicKey: validPublicKey(1));
      await h.controller.refreshCommand.runAsync();

      await h.controller.revokeUserCommand.runAsync(memberId);

      expect(h.controller.revokeUserCommand.errors.value, isNull);
      final alice = h.controller.state.value!.users!.usersById[memberId]!;
      expect(alice.isRemoved, isTrue, reason: '§5: a non-null removedAt is a revocation tombstone');
    });

    test('refuses to revoke the owner', () async {
      final (h, result) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      await runSwallow(() => h.controller.revokeUserCommand.runAsync(result.owner.userId));
      await settleErrors(h.controller.revokeUserCommand);

      expect(h.controller.revokeUserCommand.errors.value, isNotNull);
      expect(h.controller.revokeUserCommand.errors.value!.error, isA<UserDeviceError>());
      expect(h.controller.state.value!.users!.usersById[result.owner.userId]!.isRemoved, isFalse);
    });
  });

  group('revokeDeviceCommand —', () {
    test('tombstones a device in the operator registry', () async {
      final (h, result) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      await h.controller.revokeDeviceCommand.runAsync(result.device.uuid);

      expect(h.controller.revokeDeviceCommand.errors.value, isNull);
      final device = h.controller.state.value!.devices!.devicesById[result.device.uuid]!;
      expect(device.isRemoved, isTrue);
    });

    test('does not revoke the operator user or their key (§7)', () async {
      final (h, result) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      await h.controller.revokeDeviceCommand.runAsync(result.device.uuid);

      // §7: "Revoking a device ID does not independently revoke a holder of
      // the user key." The user's record stays active and the user key (and
      // its seed) is untouched — only new contributions from that device ID
      // stop being accepted.
      final users = h.controller.state.value!.users!;
      expect(users.usersById[result.owner.userId]!.isRemoved, isFalse);
      expect(h.controller.state.value!.operator, isNotNull);
      expect(h.controller.isOperatorOwner, isTrue);
      expect(await h.controller.showSeed(), result.mnemonic, reason: 'the user key remains fully usable (§6, §7)');
    });

    test('rejects an unknown device', () async {
      final (h, _) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      await runSwallow(() => h.controller.revokeDeviceCommand.runAsync('unknown-device-uuid'));
      await settleErrors(h.controller.revokeDeviceCommand);

      expect(h.controller.revokeDeviceCommand.errors.value, isNotNull);
      expect(h.controller.revokeDeviceCommand.errors.value!.error, isA<UserDeviceError>());
    });
  });

  group('renameDeviceCommand —', () {
    test('renames the local device and persists it', () async {
      final (h, _) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      await h.controller.renameDeviceCommand.runAsync('My Laptop');

      expect(h.controller.renameDeviceCommand.errors.value, isNull);
      expect(h.controller.state.value!.device!.name, 'My Laptop');
      // The persistent device state survives a fresh service read.
      final device = await h.deviceService.ensureDevice(UserDeviceHarness.root, UserDeviceHarness.vaultId);
      expect(device.name, 'My Laptop');
    });

    test('rejects an empty name', () async {
      final (h, _) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      await runSwallow(() => h.controller.renameDeviceCommand.runAsync('   '));
      await settleErrors(h.controller.renameDeviceCommand);

      expect(h.controller.renameDeviceCommand.errors.value, isNotNull);
      expect(h.controller.state.value!.device!.name, isNot(''));
    });
  });

  group('showSeed —', () {
    test('reconstructs the 24-word mnemonic from secure storage', () async {
      final (h, result) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      final seed = await h.controller.showSeed();
      expect(seed, isNotNull);
      expect(seed, result.mnemonic);
      expect(seed!.split(' ').length, 24);
      expect(bip39.validateMnemonic(seed), isTrue);
    });

    test('returns null when the vault has no identity', () async {
      final h = await buildUserDeviceHarness();

      expect(await h.controller.showSeed(), isNull);
    });
  });

  group('state —', () {
    test('resets to null when the vault closes', () async {
      final (h, _) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();
      expect(h.controller.state.value, isNotNull);

      h.vault.currentVault.value = null;
      expect(h.controller.state.value, isNull);
    });
  });

  group('identity affordances (§2, §3.3) —', () {
    test('a fresh device of an owned vault is offered restore, not bootstrap (§2)', () async {
      // Device A: an owned vault (owner + registries from vault creation).
      final a = await buildOnboardedHarness();
      // Device B: same synced registry, but a fresh machine (no identity, no
      // local device) — the "restore from seed" case (§3.3 authorized
      // recovery). Shared-folder contents MUST NOT establish or replace the
      // owner key (§2), so bootstrap is not offered.
      final b = await buildFreshDeviceOf(a.$1, a.$2.owner.userId);
      await b.controller.refreshCommand.runAsync();

      expect(b.controller.state.value!.operator, isNull);
      // The registry file is present, but without the locally trusted owner
      // key it cannot be verified on this device yet (§9 step 1) — so the
      // verified registry is null even though the vault has an owner.
      expect(b.controller.state.value!.users, isNull);
      expect(b.controller.state.value!.hasUsersRegistryFile, isTrue);
      expect(b.controller.canRestoreIdentity, isTrue);
    });

    test('an on-boarded vault offers neither bootstrap nor restore', () async {
      final (h, _) = await buildOnboardedHarness();
      await h.controller.refreshCommand.runAsync();

      expect(h.controller.canRestoreIdentity, isFalse);
    });
  });

  group('restoreIdentityCommand —', () {
    test('restores the identity from the seed and binds the device', () async {
      final (h, result) = await buildOnboardedHarness();
      // A fresh machine: same synced registry, no local identity/device.
      final b = await buildFreshDeviceOf(h, result.owner.userId);

      await b.controller.restoreIdentityCommand.runAsync((mnemonic: result.mnemonic, deviceName: null));

      expect(b.controller.restoreIdentityCommand.errors.value, isNull);
      final snapshot = b.controller.state.value!;
      // The restored identity matches the owner by public key / userId.
      expect(snapshot.operator, isNotNull);
      expect(snapshot.operator!.userId, result.owner.userId);
      expect(snapshot.operator!.publicKey, result.owner.publicKey);
      // The local device is bound (registered in the operator's registry).
      expect(snapshot.devices, isNotNull);
      expect(snapshot.devices!.devices, isNotEmpty);
    });

    test('rejects an empty seed', () async {
      final (h, result) = await buildOnboardedHarness();
      final b = await buildFreshDeviceOf(h, result.owner.userId);
      await b.controller.refreshCommand.runAsync();

      await runSwallow(() => b.controller.restoreIdentityCommand.runAsync((mnemonic: '   ', deviceName: null)));
      await settleErrors(b.controller.restoreIdentityCommand);

      expect(b.controller.restoreIdentityCommand.errors.value, isNotNull);
      expect(b.controller.restoreIdentityCommand.errors.value!.error, isA<UserDeviceError>());
      expect(b.controller.state.value!.operator, isNull);
    });
  });
}
