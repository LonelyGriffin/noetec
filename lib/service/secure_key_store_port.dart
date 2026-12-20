// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

abstract interface class ISecureKeyStore {
  Future<void> storeIdentitySeed(String vaultId, String seedBase64Url);
  Future<String?> readIdentitySeed(String vaultId);
  Future<bool> hasIdentitySeed(String vaultId);
  Future<void> deleteIdentitySeed(String vaultId);
  Future<void> storeIdentityPrivateKey(String vaultId, String identityPrivateKeyBase64Url);
  Future<String?> readIdentityPrivateKey(String vaultId);
  Future<void> deleteIdentityPrivateKey(String vaultId);
}
