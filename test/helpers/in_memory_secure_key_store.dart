// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/service/secure_key_store.dart';

/// Standalone in-memory [ISecureKeyStore] for tests, mirroring the slot
/// layout of `SecureKeyStoreImpl` (`lib/service/secure_key_store.dart`):
/// `noetec.identity_seed.<vaultId>`, `noetec.identity_seed_vault.<seed>`,
/// and `noetec.identity_private_key.<vaultId>`.
///
/// Shared by the unit-test harnesses (via `FakeSecureKeyStore` in
/// `test_fakes.dart`) and the integration tests, replacing the per-tree
/// copies that previously drifted apart (`seed.`/`private.` and
/// `identity_seed.`/`identity_private.`).
///
/// Devices have no key material of their own (openspec/reference/sync-security-v3.md §2), so the
/// store only holds the vault-scoped identity seed/private key slots and the
/// reverse seed→vault binding.
class InMemorySecureKeyStore implements ISecureKeyStore {
  final Map<String, String> _store = {};

  /// Test-only: when non-null, the delete operations throw it — fault
  /// injection for the onboarding compensation-failure paths.
  Object? deleteFailure;

  /// Test-only: when [privateReadFailure] is non-null, readIdentityPrivateKey
  /// throws it from the [failPrivateReadFromCall]-th call on (1-based; the
  /// first reads still succeed so earlier flow steps can run). Fault
  /// injection for failures after addDevice.
  Object? privateReadFailure;
  int failPrivateReadFromCall = -1;
  int _privateReadCalls = 0;

  /// Test-only: unmodifiable view of the backing store (slot key → value),
  /// for orphan assertions (e.g. the reverse seed→vault binding slot).
  Map<String, String> get debugStore => Map.unmodifiable(_store);

  /// Test-only: whether [key] is present in the backing store. Used to assert
  /// that the retired device-key slot is never written (openspec/reference/sync-security-v3.md §2:
  /// a device holds no independent private key).
  bool debugContainsKey(String key) => _store.containsKey(key);

  String _key(String prefix, String vaultId) => '$prefix.$vaultId';

  @override
  Future<void> storeIdentitySeed(String vaultId, String seedBase64Url) async {
    _store[_key('noetec.identity_seed', vaultId)] = seedBase64Url;
  }

  @override
  Future<String?> readIdentitySeed(String vaultId) async => _store[_key('noetec.identity_seed', vaultId)];

  @override
  Future<bool> hasIdentitySeed(String vaultId) async => _store.containsKey(_key('noetec.identity_seed', vaultId));

  @override
  Future<void> deleteIdentitySeed(String vaultId) async {
    final failure = deleteFailure;
    if (failure != null) {
      Error.throwWithStackTrace(failure, StackTrace.current);
    }
    _store.remove(_key('noetec.identity_seed', vaultId));
  }

  @override
  Future<void> storeSeedVaultBinding(String seedBase64Url, String vaultId) async {
    _store[_key('noetec.identity_seed_vault', seedBase64Url)] = vaultId;
  }

  @override
  Future<String?> readSeedVaultBinding(String seedBase64Url) async => _store[_key('noetec.identity_seed_vault', seedBase64Url)];

  @override
  Future<void> deleteSeedVaultBinding(String seedBase64Url) async {
    final failure = deleteFailure;
    if (failure != null) {
      Error.throwWithStackTrace(failure, StackTrace.current);
    }
    _store.remove(_key('noetec.identity_seed_vault', seedBase64Url));
  }

  @override
  Future<void> storeIdentityPrivateKey(String vaultId, String identityPrivateKeyBase64Url) async {
    _store[_key('noetec.identity_private_key', vaultId)] = identityPrivateKeyBase64Url;
  }

  @override
  Future<String?> readIdentityPrivateKey(String vaultId) async {
    _privateReadCalls++;
    final failure = privateReadFailure;
    if (failure != null && failPrivateReadFromCall > 0 && _privateReadCalls >= failPrivateReadFromCall) {
      Error.throwWithStackTrace(failure, StackTrace.current);
    }
    return _store[_key('noetec.identity_private_key', vaultId)];
  }

  @override
  Future<void> deleteIdentityPrivateKey(String vaultId) async {
    final failure = deleteFailure;
    if (failure != null) {
      Error.throwWithStackTrace(failure, StackTrace.current);
    }
    _store.remove(_key('noetec.identity_private_key', vaultId));
  }
}
