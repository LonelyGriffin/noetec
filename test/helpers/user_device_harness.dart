// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:command_it/command_it.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/service/onboarding_service.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/systems/registry_system/registry_service.dart';
import 'package:noetec/systems/registry_system/registry_signing.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

import 'test_fakes.dart';

/// A [FakeFileSystemService] with injectable write failures for the
/// failure-compensation tests.
class UserDeviceTestFs extends FakeFileSystemService {
  bool Function(String path)? failWritesWhere;

  @override
  Future<void> writeFile(String path, String content) async {
    final predicate = failWritesWhere;
    if (predicate != null && predicate(path)) {
      throw StateError('injected write failure for $path');
    }
    await super.writeFile(path, content);
  }
}

/// One in-memory "device" running the real identity/registry/onboarding stack
/// against an in-memory vault, plus a [UserDeviceController] under test.
///
/// The same real services the app wires (via get_it) are used, so the
/// controller is exercised end-to-end (signing, reconciliation, secure
/// storage) with no filesystem.
final class UserDeviceHarness {
  UserDeviceHarness._({
    required this.fs,
    required this.keyStore,
    required this.deviceService,
    required this.userService,
    required this.registry,
    required this.vault,
    required this.onboarding,
    required this.controller,
    required this.signing,
    required this.trustStore,
  });

  final UserDeviceTestFs fs;
  final FakeSecureKeyStore keyStore;
  final DeviceServiceImpl deviceService;
  final UserServiceImpl userService;
  final RegistryServiceImpl registry;
  final VaultSystem vault;
  final OnboardingServiceImpl onboarding;
  final UserDeviceController controller;
  final RegistrySigning signing;
  final TrustStoreImpl trustStore;

  static final String root = p.join('vault');
  static const String vaultId = 'v1';
}

/// Every harness created this run, disposed exactly once in the test's
/// tearDown (the controller and the vault both subscribe to the vault
/// notifier and must be released).
final _harnessesToDispose = <UserDeviceHarness>[];

void disposeUserDeviceHarnesses() {
  for (final h in _harnessesToDispose) {
    h.controller.dispose();
    h.vault.dispose();
  }
  _harnessesToDispose.clear();
}

/// Builds a fresh in-memory stack with the vault **open** but no identity
/// (the caller runs onboarding).
Future<UserDeviceHarness> buildUserDeviceHarness() async {
  final fs = UserDeviceTestFs();
  final keyStore = FakeSecureKeyStore();
  // Real `IdServiceImpl` (uuid v4): the device UUID must be a 32-hex value because
  // `DeviceIdentity.truncatedDeviceId` is `uuid.replaceAll('-','').substring(0,8)`
  // (an HLC node id) — the shared `FakeIdService`'s `test-id-N` ids are too short.
  final idService = IdServiceImpl();
  final crypto = CryptoServiceImpl();
  final signing = RegistrySigning(crypto);

  final deviceService = DeviceServiceImpl(fs, idService);
  final userService = UserServiceImpl(fs, idService, crypto, keyStore);
  final vault = VaultSystem(fs, FakeRecentVaultsStore(), idService, deviceService, onVaultCreated: (_) async {});
  final hlc = HlcServiceImpl(vault, deviceService);
  final trustStore = TrustStoreImpl(fs);
  final registry = RegistryServiceImpl(fileSystem: fs, hlcService: hlc, crypto: crypto, userService: userService, vaultSystem: vault, trustStore: trustStore);
  final onboarding = OnboardingServiceImpl(
    fileSystem: fs,
    deviceService: deviceService,
    userService: userService,
    registry: registry,
    crypto: crypto,
    idService: idService,
    vaultSystem: vault,
    secureKeyStore: keyStore,
    trustStore: trustStore,
  );
  final controller = UserDeviceController(
    vaultSystem: vault,
    userService: userService,
    deviceService: deviceService,
    registry: registry,
    onboarding: onboarding,
    secureKeyStore: keyStore,
    fileSystem: fs,
  );

  // "Open" the vault the way VaultSystem does: the device is guaranteed
  // before currentVault is set (HlcServiceImpl's listener needs it).
  await fs.createDirectory(p.join(UserDeviceHarness.root, '.noetec'));
  await deviceService.ensureDevice(UserDeviceHarness.root, UserDeviceHarness.vaultId);
  vault.currentVault.value = VaultEntity(id: UserDeviceHarness.vaultId, name: 'Vault', rootPath: UserDeviceHarness.root, createdAt: DateTime(2026));

  final harness = UserDeviceHarness._(
    fs: fs,
    keyStore: keyStore,
    deviceService: deviceService,
    userService: userService,
    registry: registry,
    vault: vault,
    onboarding: onboarding,
    controller: controller,
    signing: signing,
    trustStore: trustStore,
  );
  _harnessesToDispose.add(harness);
  return harness;
}

/// Convenience: open an on-boarded owner vault (owner identity + first device
/// + `users.json` + `devices/<ownerId>.json`).
Future<(UserDeviceHarness, CreateVaultResult)> buildOnboardedHarness() async {
  final h = await buildUserDeviceHarness();
  final result = await h.onboarding.createVaultOnboarding(ownerName: 'Owner', deviceName: 'First Laptop');
  return (h, result);
}

/// Runs [start] and swallows any error a [Command.runAsync] rethrows after
/// routing it through the error filter. Callers observe the failure on the
/// command's [Command.errors] notifier via [settleErrors].
Future<void> runSwallow(Future<void> Function() start) async {
  try {
    await start();
  } catch (_) {
    // Expected for the error paths under test.
  }
}

/// Waits until [command] has recorded an error on its [Command.errors]
/// notifier (populated by a deferred `listen_it` listener). Pass [tester] in
/// widget tests to pump fake time instead of wall-clock delays.
Future<void> settleErrors(Command command, {WidgetTester? tester}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (command.errors.value == null && DateTime.now().isBefore(deadline)) {
    if (tester != null) {
      await tester.pump(const Duration(milliseconds: 2));
    } else {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }
}

/// A 32-byte base64url Ed25519 public key (valid, for "add user" inputs).
String validPublicKey(int seed) {
  final bytes = List<int>.generate(32, (i) => (seed + i * 7) & 0xff);
  return base64UrlEncodeNoPad(bytes);
}

/// Builds a "fresh machine" harness: a brand-new device/identity state but the
/// same synced `.sync/` registry files as [onboarded], so the restore-from-seed
/// path (a `users.json` owner exists but this device has no identity) is
/// exercised. Mirrors the onboarding restore test's device-B setup.
Future<UserDeviceHarness> buildFreshDeviceOf(UserDeviceHarness onboarded, String ownerUserId) async {
  final b = await buildUserDeviceHarness();
  // Bring over the synced registry files (users.json + the owner's device file).
  b.fs.dirs.addAll({p.join(UserDeviceHarness.root, '.noetec'), p.join(UserDeviceHarness.root, '.sync'), p.join(UserDeviceHarness.root, '.sync', 'devices')});
  final usersPath = p.join(UserDeviceHarness.root, '.sync', 'users.json');
  final usersJson = onboarded.fs.files[usersPath];
  if (usersJson != null) {
    b.fs.files[usersPath] = usersJson;
  }
  final devicePath = p.join(UserDeviceHarness.root, '.sync', 'devices', '$ownerUserId.json');
  final deviceFile = onboarded.fs.files[devicePath];
  if (deviceFile != null) {
    b.fs.files[devicePath] = deviceFile;
  }
  // Wipe the local identity/device so this is a clean machine (restore
  // regenerates the device and re-binds it). This harness's key store is fresh
  // (buildUserDeviceHarness creates a new one), so no identity secret lingers.
  b.fs.files.remove(p.join(UserDeviceHarness.root, '.noetec', 'identity.json'));
  b.fs.files.remove(p.join(UserDeviceHarness.root, '.noetec', 'device.json'));
  b.deviceService.clear();
  return b;
}
