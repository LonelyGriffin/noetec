// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:get_it/get_it.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/service/onboarding_service.dart';
import 'package:noetec/service/secure_key_store.dart';
import 'package:noetec/service/settings_service.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/service/vault_file_service.dart';
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/registry_system/registry_service.dart';
import 'package:noetec/systems/sync_v3_system/sync_v3_system.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/user_input_system/user_input_service.dart';
import 'package:noetec/systems/vault/rename_controller.dart';
import 'package:noetec/systems/vault/vault_repository.dart';
import 'package:noetec/systems/vault/vault_system.dart';

Future<void> configureDI({IFileSystemService? fileSystem, ISettingsService? settings, ISecureKeyStore? secureKeyStore}) async {
  final getIt = GetIt.instance;

  getIt.debugEventsEnabled = true;

  getIt.registerSingleton<IIdService>(IdService());
  getIt.registerSingleton<IFileSystemService>(fileSystem ?? FileSystemServiceImpl());
  getIt.registerSingleton<ISettingsService>(settings ?? SettingsServiceImpl());
  getIt.registerSingleton<ISecureKeyStore>(secureKeyStore ?? SecureKeyStoreImpl());
  getIt.registerSingleton<ICryptoService>(CryptoServiceImpl());
  getIt.registerSingleton<IDeviceService>(DeviceServiceImpl(getIt<IFileSystemService>(), getIt<IIdService>()));
  getIt.registerSingleton<IUserService>(UserServiceImpl(getIt<IFileSystemService>(), getIt<IIdService>(), getIt<ICryptoService>(), getIt<ISecureKeyStore>()));
  getIt.registerSingleton<ITrustStore>(TrustStoreImpl(getIt<IFileSystemService>()));
  getIt.registerSingleton<IVaultRepository>(VaultRepositoryImpl(getIt<ISettingsService>()));
  // Vault creation establishes the owner (sync-security-v3 §3.1); the
  // bootstrap callback is mandatory. The wiring is a lazy closure — injecting
  // IOnboardingService into VaultSystem would create a dependency cycle
  // (onboarding already depends on VaultSystem) — resolved only when a vault
  // is actually created, after both are registered.
  getIt.registerSingleton<VaultSystem>(
    VaultSystem(
      getIt<IFileSystemService>(),
      getIt<IVaultRepository>(),
      getIt<IIdService>(),
      getIt<IDeviceService>(),
      onVaultCreated: (vault) => getIt<IOnboardingService>().createVaultOnboarding(ownerName: 'Owner'),
    ),
    dispose: (system) => system.dispose(),
  );
  // The sync v3 derived index (STORAGE_REDESIGN_PLAN.md этап 6): the
  // rebuildable `.noetec/cache/index.sqlite`, bound to the open vault
  // (worker isolate + sync v3 watcher). No-op while no vault is open.
  getIt.registerSingleton<IndexSystem>(IndexSystem(vaultSystem: getIt<VaultSystem>()), dispose: (system) => system.dispose());
  // PageSystem loads strict JSON v4 projections only; it awaits the storage
  // runtime (below) through the lazy closure to avoid the DI cycle.
  getIt.registerSingleton<PageSystem>(
    PageSystem(getIt<IIdService>(), getIt<IFileSystemService>(), getIt<VaultSystem>(), storageReady: () => getIt<SyncV3System>().ready),
    dispose: (system) => system.dispose(),
  );
  getIt.registerSingleton<HlcService>(HlcService(getIt<VaultSystem>(), getIt<IDeviceService>()));
  getIt.registerSingleton<IRegistryService>(
    RegistryServiceImpl(
      fileSystem: getIt<IFileSystemService>(),
      hlcService: getIt<HlcService>(),
      crypto: getIt<ICryptoService>(),
      userService: getIt<IUserService>(),
      vaultSystem: getIt<VaultSystem>(),
      trustStore: getIt<ITrustStore>(),
    ),
  );
  getIt.registerSingleton<IOnboardingService>(
    OnboardingServiceImpl(
      fileSystem: getIt<IFileSystemService>(),
      deviceService: getIt<IDeviceService>(),
      userService: getIt<IUserService>(),
      registry: getIt<IRegistryService>(),
      crypto: getIt<ICryptoService>(),
      idService: getIt<IIdService>(),
      vaultSystem: getIt<VaultSystem>(),
      secureKeyStore: getIt<ISecureKeyStore>(),
      trustStore: getIt<ITrustStore>(),
    ),
  );
  // The onboarding bootstrap itself is wired as VaultSystem's mandatory
  // onVaultCreated callback at registration time above.
  getIt.registerSingleton<UserDeviceController>(
    UserDeviceController(
      vaultSystem: getIt<VaultSystem>(),
      userService: getIt<IUserService>(),
      deviceService: getIt<IDeviceService>(),
      registry: getIt<IRegistryService>(),
      onboarding: getIt<IOnboardingService>(),
      secureKeyStore: getIt<ISecureKeyStore>(),
      fileSystem: getIt<IFileSystemService>(),
    ),
  );
  // The sync v3 vault runtime (STORAGE_REDESIGN_PLAN.md этап 7): writer
  // state, owner journal, save pipeline (§12), sync rounds, projections,
  // conflict surfaces. It binds to the open vault after onboarding.
  getIt.registerSingleton<SyncV3System>(
    SyncV3System(
      vaultSystem: getIt<VaultSystem>(),
      indexSystem: getIt<IndexSystem>(),
      registry: getIt<IRegistryService>(),
      userService: getIt<IUserService>(),
      deviceService: getIt<IDeviceService>(),
      trustStore: getIt<ITrustStore>(),
      crypto: getIt<ICryptoService>(),
      idService: getIt<IIdService>(),
      hlcService: getIt<HlcService>(),
    )..init(),
    dispose: (system) => system.dispose(),
  );
  getIt.registerSingleton<PersistenceSystem>(
    PersistenceSystem(pageSystem: getIt<PageSystem>(), sync: getIt<SyncV3System>(), vaultSystem: getIt<VaultSystem>()),
    dispose: (system) => system.dispose(),
  );
  getIt.registerSingleton<VaultFileService>(
    VaultFileService(getIt<IFileSystemService>(), getIt<VaultSystem>(), getIt<PageSystem>(), getIt<SyncV3System>()),
    dispose: (service) => service.dispose(),
  );
  getIt.registerSingleton<RenameController>(RenameController(getIt<VaultFileService>(), getIt<VaultSystem>()), dispose: (controller) => controller.dispose());
  getIt.registerSingleton<UserInputService>(UserInputService(getIt<PageSystem>(), getIt<PersistenceSystem>()));
}
