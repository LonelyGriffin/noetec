// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:path/path.dart' as p;

import '../entity/user/user_identity.dart';
import 'crypto_service.dart';
import 'file_system_port.dart';
import 'id_service.dart';
import 'secure_key_store_port.dart';

/// A freshly created user identity.
///
/// [mnemonic] is the 24-word BIP39 backup of the 32-byte entropy seed. It is
/// shown once at creation for backup (decisions-rationale.md §Vault-scoped user keys and signed device registries). The 32-byte entropy seed
/// from which it is derived — not the mnemonic itself — is persisted in secure
/// storage so the identity can be restored on other devices.
final class CreatedIdentity {
  const CreatedIdentity({required this.identity, required this.mnemonic});

  final UserIdentity identity;

  /// 24-word BIP39 mnemonic (backup of the 32-byte entropy seed).
  final String mnemonic;
}

/// Why a [UserServiceError] was raised.
enum UserServiceErrorReason {
  /// The requested private key belongs to a user that is not the identity
  /// currently loaded for the active vault.
  identityMismatch,

  /// The identity private key slot is empty in secure storage.
  privateKeyMissing,
}

/// A typed domain failure of [IUserService].
///
/// Extends [StateError] (with the internal detail as the message) so existing
/// `on StateError` handling keeps working; the detail is for logs only and
/// must never be shown in the UI.
final class UserServiceError extends StateError {
  UserServiceError(this.reason, [String? detail]) : super(detail ?? reason.name);

  final UserServiceErrorReason reason;
}

/// The strict BIP39 check shared by identity restore and the onboarding
/// recovery flow: validates [mnemonic] and returns the 32-byte entropy seed
/// behind it (decisions-rationale.md §Vault-scoped user keys and signed device registries: the mnemonic is only a human-readable backup of the
/// seed). Throws [ArgumentError] when [mnemonic] is not a valid BIP39 phrase.
Uint8List entropyFromMnemonic(String mnemonic) {
  if (!bip39.validateMnemonic(mnemonic)) {
    throw ArgumentError.value(mnemonic, 'mnemonic', 'Invalid BIP39 mnemonic');
  }
  return _hexToBytes(bip39.mnemonicToEntropy(mnemonic));
}

/// Converts a lowercase hex string (as returned by `bip39.mnemonicToEntropy`)
/// into its byte representation.
Uint8List _hexToBytes(String hex) {
  final bytes = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return bytes;
}

/// Manages the local, vault-scoped user identity for a vault (decisions-rationale.md §Vault-scoped user keys and signed device registries, openspec/reference/sync-security-v3.md §2).
///
/// Responsibilities:
/// - Create an identity: 32 random bytes → 24-word BIP39 mnemonic (backup) →
///   HKDF-SHA256 → Ed25519 identity key pair. The key is **vault-scoped**:
///   one current key per vault, never reused between vaults (§2).
/// - Restore an identity from a BIP39 mnemonic (deterministic — yields the
///   same identity key as creation). Restore is rejected when the seed is
///   already bound to a different vault on this device (§2).
/// - Persist the public identity to `.noetec/identity.json` (non-synced;
///   v2 shape: `userId`, `name`, `publicKey` — no role/authorization fields).
/// - Keep the seed and identity private key in flutter_secure_storage only.
abstract interface class IUserService {
  /// The identity currently loaded for the active vault, if any.
  UserIdentity? get currentIdentity;

  /// Creates a new identity for [vaultRootPath].
  ///
  /// Generates 32 random bytes, derives the BIP39 mnemonic and the Ed25519
  /// key pair, persists the public identity and stores the secrets.
  Future<CreatedIdentity> createIdentity(String vaultRootPath, String vaultId, {String name = 'Default User'});

  /// Restores an identity from a 24-word BIP39 [mnemonic].
  ///
  /// Deterministic: the same mnemonic always yields the same identity **key**
  /// (public/private). [userId] (when omitted) is read from an existing
  /// `identity.json`, else a fresh UUID is generated — i.e. on a clean device
  /// only `publicKey` is deterministic, while `userId`/`name` are not; the
  /// authoritative source of `userId` is the vault's owner-signed
  /// `users.json` registry (resolved by the caller, see `OnboardingService`).
  ///
  /// Throws [StateError] when the seed behind [mnemonic] is already bound to
  /// a **different** vault on this device: keys MUST NOT be reused between
  /// vaults (openspec/reference/sync-security-v3.md §2). The vault-scoped binding is kept in secure
  /// storage (see [_persistIdentity]) and is local, non-synced state.
  Future<UserIdentity> restoreIdentity(String vaultRootPath, String vaultId, String mnemonic, {String? userId});

  /// Loads the identity from `.noetec/identity.json` if present.
  Future<UserIdentity?> loadIdentity(String vaultRootPath);

  /// The base64url Ed25519 identity private key of [userId] in [vaultId],
  /// resolvable only when the identity currently loaded for the active vault
  /// (see [loadIdentity]/[currentIdentity]) is that user — a user signs only
  /// their own authority scope (the owner signs `users.json`, a user signs
  /// their device file, openspec/reference/sync-security-v3.md §5/§7).
  ///
  /// Callers must have loaded the identity for the active vault earlier in
  /// the same flow; the check is against the in-memory [currentIdentity], so
  /// no second disk read happens inside one operation.
  ///
  /// Throws [UserServiceError] ([UserServiceErrorReason.identityMismatch] when
  /// the loaded identity is not [userId],
  /// [UserServiceErrorReason.privateKeyMissing] when the secure-storage slot
  /// is empty).
  Future<String> identityPrivateKeyFor(String vaultId, String userId);

  /// Deletes `.noetec/identity.json` and clears the in-memory
  /// [currentIdentity].
  ///
  /// Onboarding compensation uses this when a flow that created an identity
  /// fails afterwards: the public identity file must not outlive the flow, and
  /// no caller may observe the deleted identity through [currentIdentity]
  /// (the services' in-memory state must never reference rolled-back state).
  Future<void> deleteIdentity(String vaultRootPath);

  /// Clears the in-memory identity.
  void clear();
}

class UserServiceImpl implements IUserService {
  final IFileSystemService _fileSystem;
  final IIdService _idService;
  final ICryptoService _cryptoService;
  final ISecureKeyStore _secureKeyStore;
  final Random _random;
  UserIdentity? _currentIdentity;

  UserServiceImpl(this._fileSystem, this._idService, this._cryptoService, this._secureKeyStore, {Random? random}) : _random = random ?? Random.secure();

  @override
  UserIdentity? get currentIdentity => _currentIdentity;

  String _identityPath(String vaultRootPath) => p.join(vaultRootPath, '.noetec', 'identity.json');

  Uint8List _randomEntropy() {
    final entropy = Uint8List(32);
    for (var i = 0; i < entropy.length; i++) {
      entropy[i] = _random.nextInt(256);
    }
    return entropy;
  }

  @override
  Future<CreatedIdentity> createIdentity(String vaultRootPath, String vaultId, {String name = 'Default User'}) async {
    final entropy = _randomEntropy();
    final mnemonic = bip39.entropyToMnemonic(entropy.map((b) => b.toRadixString(16).padLeft(2, '0')).join());
    final identity = await _persistIdentity(vaultRootPath, vaultId, entropy: entropy, userId: _idService.generateId(), name: name);
    return CreatedIdentity(identity: identity, mnemonic: mnemonic);
  }

  @override
  Future<UserIdentity> restoreIdentity(String vaultRootPath, String vaultId, String mnemonic, {String? userId}) async {
    final entropy = entropyFromMnemonic(mnemonic);
    await _rejectCrossVaultReuse(vaultId, entropy);

    final existing = await loadIdentity(vaultRootPath);
    final resolvedUserId = userId ?? existing?.userId ?? _idService.generateId();
    return _persistIdentity(vaultRootPath, vaultId, entropy: entropy, userId: resolvedUserId, name: existing?.name ?? 'Restored User');
  }

  /// Vault-scoping guard (openspec/reference/sync-security-v3.md §2): the seed behind [entropy]
  /// must not be restored into a vault other than the one it is already bound
  /// to on this device.
  ///
  /// The binding is kept in secure storage through the typed reverse-binding
  /// slot of [ISecureKeyStore]: [_persistIdentity] stores the seed under the
  /// vault id and the vault id under the seed. Both slots hold only local,
  /// non-synced state; the reverse slot contains the vault id, never key
  /// material.
  Future<void> _rejectCrossVaultReuse(String vaultId, Uint8List entropy) async {
    final seedBase64Url = base64UrlEncodeNoPad(entropy);
    final boundVaultId = await _secureKeyStore.readSeedVaultBinding(seedBase64Url);
    if (boundVaultId != null && boundVaultId != vaultId) {
      throw StateError(
        'this recovery seed is already bound to vault "$boundVaultId" on this device; '
        'sync-security-v3 §2 forbids reusing a vault key between vaults',
      );
    }
  }

  /// Derives the key pair from [entropy], stores the secrets, and writes
  /// `.noetec/identity.json`.
  ///
  /// Two secure-storage slots are written: the seed under the vault id (the
  /// slot the rest of the app reads) and the vault id under the seed (the
  /// reverse binding that lets [restoreIdentity] reject cross-vault key
  /// reuse, §2). Neither slot is synced; the reverse slot holds no key
  /// material.
  Future<UserIdentity> _persistIdentity(String vaultRootPath, String vaultId, {required Uint8List entropy, required String userId, required String name}) async {
    final seedBase64Url = base64UrlEncodeNoPad(entropy);
    final keyPair = await _cryptoService.deriveIdentityKeyPair(entropy);

    await _secureKeyStore.storeIdentitySeed(vaultId, seedBase64Url);
    await _secureKeyStore.storeSeedVaultBinding(seedBase64Url, vaultId);
    await _secureKeyStore.storeIdentityPrivateKey(vaultId, keyPair.privateKeyBase64Url);

    final identity = UserIdentity(userId: userId, name: name, publicKey: keyPair.publicKeyBase64Url);

    final noetecDir = p.join(vaultRootPath, '.noetec');
    if (!await _fileSystem.directoryExists(noetecDir)) {
      await _fileSystem.createDirectory(noetecDir);
    }
    await _fileSystem.writeFile(_identityPath(vaultRootPath), jsonEncode(identity.toJson()));

    _currentIdentity = identity;
    return identity;
  }

  @override
  Future<UserIdentity?> loadIdentity(String vaultRootPath) async {
    final path = _identityPath(vaultRootPath);
    if (!await _fileSystem.fileExists(path)) return null;
    final content = await _fileSystem.readFile(path);
    final identity = UserIdentity.fromJson(jsonDecode(content) as Map<String, dynamic>);
    _currentIdentity = identity;
    return identity;
  }

  @override
  Future<String> identityPrivateKeyFor(String vaultId, String userId) async {
    final identity = _currentIdentity;
    if (identity == null || identity.userId != userId) {
      throw UserServiceError(UserServiceErrorReason.identityMismatch, 'local identity is not $userId');
    }
    final key = await _secureKeyStore.readIdentityPrivateKey(vaultId);
    if (key == null) {
      throw UserServiceError(UserServiceErrorReason.privateKeyMissing, 'no identity private key in secure storage for user $userId');
    }
    return key;
  }

  @override
  Future<void> deleteIdentity(String vaultRootPath) async {
    final path = _identityPath(vaultRootPath);
    if (await _fileSystem.fileExists(path)) {
      await _fileSystem.deleteFile(path);
    }
    // The in-memory identity referenced the deleted file; drop it so no
    // caller observes rolled-back state through currentIdentity.
    _currentIdentity = null;
  }

  @override
  void clear() {
    _currentIdentity = null;
  }
}
