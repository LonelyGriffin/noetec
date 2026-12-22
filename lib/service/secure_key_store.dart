// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'secure_key_store_port.dart';

export 'secure_key_store_port.dart';

class SecureKeyStoreImpl implements ISecureKeyStore {
  SecureKeyStoreImpl({FlutterSecureStorage? storage}) : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  @override
  Future<void> storeIdentitySeed(String vaultId, String seedBase64Url) async {
    await _storage.write(key: 'noetec.identity_seed.$vaultId', value: seedBase64Url);
  }

  @override
  Future<String?> readIdentitySeed(String vaultId) async {
    return _storage.read(key: 'noetec.identity_seed.$vaultId');
  }

  @override
  Future<bool> hasIdentitySeed(String vaultId) async {
    final value = await _storage.read(key: 'noetec.identity_seed.$vaultId');
    return value != null;
  }

  @override
  Future<void> deleteIdentitySeed(String vaultId) async {
    await _storage.delete(key: 'noetec.identity_seed.$vaultId');
  }

  @override
  Future<void> storeSeedVaultBinding(String seedBase64Url, String vaultId) async {
    await _storage.write(key: 'noetec.identity_seed_vault.$seedBase64Url', value: vaultId);
  }

  @override
  Future<String?> readSeedVaultBinding(String seedBase64Url) async {
    final bound = await _storage.read(key: 'noetec.identity_seed_vault.$seedBase64Url');
    if (bound != null) return bound;
    return readIdentitySeed(seedBase64Url);
  }

  @override
  Future<void> deleteSeedVaultBinding(String seedBase64Url) async {
    try {
      await _storage.delete(key: 'noetec.identity_seed_vault.$seedBase64Url');
    } finally {
      await deleteIdentitySeed(seedBase64Url);
    }
  }

  @override
  Future<void> storeIdentityPrivateKey(String vaultId, String identityPrivateKeyBase64Url) async {
    await _storage.write(key: 'noetec.identity_private_key.$vaultId', value: identityPrivateKeyBase64Url);
  }

  @override
  Future<String?> readIdentityPrivateKey(String vaultId) async {
    return _storage.read(key: 'noetec.identity_private_key.$vaultId');
  }

  @override
  Future<void> deleteIdentityPrivateKey(String vaultId) async {
    await _storage.delete(key: 'noetec.identity_private_key.$vaultId');
  }
}
