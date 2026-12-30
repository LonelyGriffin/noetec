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
import 'package:noetec/systems/index_system/index_system.dart';
import 'package:noetec/systems/page_system/page_catalog_service.dart';
import 'package:noetec/systems/page_system/page_rename_controller.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/registry_system/registry_service.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/user_input_system/user_input_service.dart';
import 'package:noetec/systems/vault/recent_vaults_store.dart';
import 'package:noetec/systems/vault/vault_system.dart';

Future<void> configureDI({IFileSystemService? fileSystem, ISettingsService? settings, ISecureKeyStore? secureKeyStore}) async {
  final getIt = GetIt.instance;

  getIt.debugEventsEnabled = true;

  getIt.registerSingleton<IIdService>(IdServiceImpl());
  getIt.registerSingleton<IFileSystemService>(fileSystem ?? FileSystemServiceImpl());
  getIt.registerSingleton<ISettingsService>(settings ?? SettingsServiceImpl());
  getIt.registerSingleton<ISecureKeyStore>(secureKeyStore ?? SecureKeyStoreImpl());
  getIt.registerSingleton<ICryptoService>(CryptoServiceImpl());
  getIt.registerSingleton<IDeviceService>(DeviceServiceImpl(getIt<IFileSystemService>(), getIt<IIdService>()));
  getIt.registerSingleton<IUserService>(UserServiceImpl(getIt<IFileSystemService>(), getIt<IIdService>(), getIt<ICryptoService>(), getIt<ISecureKeyStore>()));
  getIt.registerSingleton<ITrustStore>(TrustStoreImpl(getIt<IFileSystemService>()));
  getIt.registerSingleton<IRecentVaultsStore>(RecentVaultsStore(getIt<ISettingsService>()));
  // Vault creation establishes the owner (openspec/reference/sync-security-v3.md §3.1); the
  // bootstrap callback is mandatory. The wiring is a lazy closure — injecting
  // IOnboardingService into VaultSystem would create a dependency cycle
  // (onboarding already depends on VaultSystem) — resolved only when a vault
  // is actually created, after both are registered.
  getIt.registerSingleton<VaultSystem>(
    VaultSystem(
      getIt<IFileSystemService>(),
      getIt<IRecentVaultsStore>(),
      getIt<IIdService>(),
      getIt<IDeviceService>(),
      onVaultCreated: (vault) => getIt<IOnboardingService>().createVaultOnboarding(ownerName: 'Owner'),
    ),
    dispose: (system) => system.dispose(),
  );
  // The derived index (decisions-rationale.md §Local writer state and rebuildable index): the rebuildable
  // `.noetec/cache/index.sqlite` on a worker isolate plus the sync-area
  // watcher. No-op while no vault is open.
  getIt.registerSingleton<IndexSystem>(IndexSystem(vaultSystem: getIt<VaultSystem>()), dispose: (system) => system.dispose());
  // PageSystem reads pages through the storage runtime; the lazy closures
  // avoid a DI cycle.
  getIt.registerSingleton<PageSystem>(
    PageSystem(
      getIt<IIdService>(),
      getIt<IFileSystemService>(),
      getIt<VaultSystem>(),
      storageReady: () => getIt<VaultRuntimeAdapter>().ready,
      pageSource: () => getIt<VaultRuntimeAdapter>(),
    ),
    dispose: (system) => system.dispose(),
  );
  getIt.registerSingleton<HlcServiceImpl>(HlcServiceImpl(getIt<VaultSystem>(), getIt<IDeviceService>()), dispose: (service) => service.dispose());
  getIt.registerSingleton<IRegistryService>(
    RegistryServiceImpl(
      fileSystem: getIt<IFileSystemService>(),
      hlcService: getIt<HlcServiceImpl>(),
      crypto: getIt<ICryptoService>(),
      userService: getIt<IUserService>(),
      vaultSystem: getIt<VaultSystem>(),
      trustStore: getIt<ITrustStore>(),
    ),
    dispose: (service) => (service as RegistryServiceImpl).dispose(),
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
    dispose: (controller) => controller.dispose(),
  );
  // The sync v3 vault runtime (openspec/reference/sync-transactions-v3.md §12): writer state,
  // journal publication, save pipeline, sync rounds, page materialization,
  // and conflict surfaces. It binds after onboarding.
  getIt.registerSingleton<VaultRuntimeAdapter>(
    VaultRuntimeAdapter(
      vaultSystem: getIt<VaultSystem>(),
      indexSystem: getIt<IndexSystem>(),
      registry: getIt<IRegistryService>(),
      userService: getIt<IUserService>(),
      deviceService: getIt<IDeviceService>(),
      trustStore: getIt<ITrustStore>(),
      crypto: getIt<ICryptoService>(),
      idService: getIt<IIdService>(),
      hlcService: getIt<HlcServiceImpl>(),
    )..init(),
    dispose: (system) => system.dispose(),
  );
  getIt.registerSingleton<PersistenceSystem>(
    PersistenceSystem(pageSystem: getIt<PageSystem>(), sync: getIt<VaultRuntimeAdapter>(), vaultSystem: getIt<VaultSystem>()),
    dispose: (system) => system.dispose(),
  );
  getIt.registerSingleton<PageCatalogService>(PageCatalogService(getIt<VaultSystem>(), getIt<PageSystem>(), getIt<VaultRuntimeAdapter>()), dispose: (service) => service.dispose());
  getIt.registerSingleton<PageRenameController>(PageRenameController(getIt<PageCatalogService>(), getIt<VaultSystem>()), dispose: (controller) => controller.dispose());
  getIt.registerSingleton<UserInputService>(UserInputService(getIt<PageSystem>(), getIt<PersistenceSystem>()), dispose: (service) => service.dispose());
}
