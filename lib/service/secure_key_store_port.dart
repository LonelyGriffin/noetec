// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

abstract interface class ISecureKeyStore {
  Future<void> storeIdentitySeed(String vaultId, String seedBase64Url);
  Future<String?> readIdentitySeed(String vaultId);
  Future<bool> hasIdentitySeed(String vaultId);
  Future<void> deleteIdentitySeed(String vaultId);

  /// Records the vault bound to [seedBase64Url] in a dedicated slot namespace
  /// (holding only the vault id) so the seed cannot be reused in another vault.
  Future<void> storeSeedVaultBinding(String seedBase64Url, String vaultId);
  Future<String?> readSeedVaultBinding(String seedBase64Url);
  Future<void> deleteSeedVaultBinding(String seedBase64Url);

  Future<void> storeIdentityPrivateKey(String vaultId, String identityPrivateKeyBase64Url);
  Future<String?> readIdentityPrivateKey(String vaultId);
  Future<void> deleteIdentityPrivateKey(String vaultId);
}
