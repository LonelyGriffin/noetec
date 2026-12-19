// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract interface class ISecureKeyStore {
  /// Stores the 32-byte identity entropy seed (base64url) for [vaultId].
  ///
  /// ADR-0007 §2: the seed lives ONLY in flutter_secure_storage and is never
  /// written to the vault.
  Future<void> storeIdentitySeed(String vaultId, String seedBase64Url);
  Future<String?> readIdentitySeed(String vaultId);
  Future<bool> hasIdentitySeed(String vaultId);

  /// Deletes the identity seed slot for [vaultId].
  ///
  /// The same slot family also carries the reverse vault binding (the vault
  /// id stored under the seed, see UserService §2 cross-vault reuse guard), so
  /// passing the seed removes that reverse binding as well. Onboarding
  /// compensation uses this so no identity secret outlives a failed flow.
  Future<void> deleteIdentitySeed(String vaultId);

  /// Stores the 32-byte Ed25519 identity secret seed (base64url) for [vaultId].
  Future<void> storeIdentityPrivateKey(String vaultId, String identityPrivateKeyBase64Url);
  Future<String?> readIdentityPrivateKey(String vaultId);

  /// Deletes the identity private key slot for [vaultId].
  Future<void> deleteIdentityPrivateKey(String vaultId);
}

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
