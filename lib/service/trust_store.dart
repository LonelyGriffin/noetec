// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'file_system_port.dart';
import 'per_vault_lock.dart';

/// The trust-store identifier of the vault owner key.
///
/// The owner key is the vault trust root (openspec/reference/sync-security-v3.md
/// §2): it is established locally at vault creation or through a trusted
/// invitation when a user joins, and it is vault-scoped local state that
/// MUST NOT be synced.
const String kVaultOwnerKeyId = 'owner';

/// The outcome of comparing a sync key with locally established trust.
sealed class TrustDecision {
  const TrustDecision();
}

/// The observed [key] has no locally established trusted counterpart.
final class TrustUntrusted extends TrustDecision {
  const TrustUntrusted({required this.key});

  final String key;
}

/// The observed [key] equals the stored key: the key verifies normally
/// (openspec/reference/sync-security-v3.md §2, §5).
final class TrustVerified extends TrustDecision {
  const TrustVerified({required this.key});

  final String key;
}

/// Key substitution: the stored key is [storedKey] but [observedKey] was
/// observed (file-replacement attack, or a device/user that lost its key).
/// The stored key stays authoritative, the mismatch MUST be reported to the
/// user with both keys, and only [ITrustStore.confirmKey] may adopt
/// [observedKey] (openspec/reference/sync-security-v3.md §2, §9).
final class TrustSubstituted extends TrustDecision {
  const TrustSubstituted({required this.storedKey, required this.observedKey});

  final String storedKey;
  final String observedKey;
}

/// Locally established key state in `.noetec/trusted_keys.json`.
///
/// Sync observations never create trust. They only compare against existing
/// state and report missing trust or key substitution.
abstract interface class ITrustStore {
  /// Compares [publicKeyBase64Url] under [identifier] with locally established
  /// trust for the vault at [vaultRootPath].
  ///
  /// - Key not stored → untrusted; nothing is persisted.
  /// - Key equal to the stored one → verifies normally.
  /// - Key different from the stored one → key substitution: the stored key
  ///   stays authoritative, the mismatch is logged, and
  ///   [confirmKey] is required to adopt the new key.
  Future<TrustDecision> observeKey(String vaultRootPath, String identifier, String publicKeyBase64Url);

  /// Establishes [publicKeyBase64Url] as the trusted key for [identifier]
  /// when no key is pinned yet — the trusted-invitation binding
  /// (openspec/reference/sync-security-v3.md §2, §3.2 step 2: the participant establishes the
  /// vault/owner binding locally, NOT from sync contents).
  ///
  /// Idempotent when the same key is already pinned. Throws [StateError]
  /// when a *different* key is already pinned: key substitution keeps the
  /// stored key authoritative and requires an explicit [confirmKey]
  /// (openspec/reference/sync-security-v3.md §2).
  Future<void> establishKey(String vaultRootPath, String identifier, String publicKeyBase64Url);

  /// Adopts [publicKeyBase64Url] as the trusted key for [identifier] after
  /// the user confirmed a key substitution (openspec/reference/sync-security-v3.md §2).
  ///
  /// Throws [ArgumentError] if [identifier] was never pinned.
  Future<void> confirmKey(String vaultRootPath, String identifier, String publicKeyBase64Url);

  /// Removes the pinned key for [identifier], leaving every other entry
  /// untouched.
  ///
  /// Unlike [reset] (which drops the whole store), this compensates a single
  /// binding established by a failed flow without discarding pre-existing
  /// trust. No-op when [identifier] is not pinned; when the last entry is
  /// removed the store file is deleted, restoring the never-pinned state.
  Future<void> removeKey(String vaultRootPath, String identifier);

  /// Removes locally established trust for the vault.
  Future<void> reset(String vaultRootPath);

  /// The currently pinned keys, for diagnostics.
  Future<Map<String, String>> pinnedKeys(String vaultRootPath);
}

class TrustStoreImpl implements ITrustStore {
  TrustStoreImpl(this._fileSystem);

  final IFileSystemService _fileSystem;
  final Logger _logger = Logger('trust_store');
  final PerVaultLock _lock = PerVaultLock();

  /// `.noetec/trusted_keys.json` — deliberately outside the syncable
  /// `.sync/` area (openspec/reference/sync-security-v3.md §2).
  String _storePath(String vaultRootPath) => p.join(vaultRootPath, '.noetec', 'trusted_keys.json');

  @override
  Future<TrustDecision> observeKey(String vaultRootPath, String identifier, String publicKeyBase64Url) => _lock.run(vaultRootPath, () async {
    final store = await _loadStore(vaultRootPath);
    final stored = store[identifier];

    if (stored == null) {
      _logger.warning('No locally established trust for $identifier');
      return TrustUntrusted(key: publicKeyBase64Url);
    }
    if (stored == publicKeyBase64Url) {
      return TrustVerified(key: stored);
    }

    _logger.warning(
      'Key substitution detected for $identifier — stored: $stored, observed: $publicKeyBase64Url. '
      'The stored key stays authoritative until the user confirms the new key.',
    );
    return TrustSubstituted(storedKey: stored, observedKey: publicKeyBase64Url);
  });

  @override
  Future<void> establishKey(String vaultRootPath, String identifier, String publicKeyBase64Url) => _lock.run(vaultRootPath, () async {
    final store = await _loadStore(vaultRootPath);
    final stored = store[identifier];
    if (stored == publicKeyBase64Url) {
      return; // idempotent re-establishment of the same trusted binding
    }
    if (stored != null) {
      throw StateError('a different key is already trusted for $identifier; the stored key stays authoritative until the user confirms a substitution (sync-security-v3 §2)');
    }
    store[identifier] = publicKeyBase64Url;
    await _saveStore(vaultRootPath, store);
    _logger.info('Locally established trust for $identifier through a trusted invitation');
  });

  @override
  Future<void> confirmKey(String vaultRootPath, String identifier, String publicKeyBase64Url) => _lock.run(vaultRootPath, () async {
    final store = await _loadStore(vaultRootPath);
    if (!store.containsKey(identifier)) {
      throw ArgumentError.value(identifier, 'identifier', 'Cannot confirm a key substitution for an identifier that was never pinned');
    }
    store[identifier] = publicKeyBase64Url;
    await _saveStore(vaultRootPath, store);
    _logger.info('User confirmed a new locally trusted key for $identifier');
  });

  @override
  Future<void> removeKey(String vaultRootPath, String identifier) => _lock.run(vaultRootPath, () async {
    final store = await _loadStore(vaultRootPath);
    if (store.remove(identifier) == null) {
      return; // not pinned — nothing this flow established
    }
    final path = _storePath(vaultRootPath);
    if (store.isEmpty) {
      // Restore the never-pinned state exactly: no store file at all.
      if (await _fileSystem.fileExists(path)) {
        await _fileSystem.deleteFile(path);
      }
    } else {
      await _saveStore(vaultRootPath, store);
    }
    _logger.info('Removed locally established trust for $identifier');
  });

  @override
  Future<void> reset(String vaultRootPath) => _lock.run(vaultRootPath, () async {
    final path = _storePath(vaultRootPath);
    if (await _fileSystem.fileExists(path)) {
      await _fileSystem.deleteFile(path);
      _logger.info('Locally established trust reset for the vault');
    }
  });

  @override
  Future<Map<String, String>> pinnedKeys(String vaultRootPath) => _lock.run(vaultRootPath, () async {
    final store = await _loadStore(vaultRootPath);
    return Map.unmodifiable(store);
  });

  /// Reads and decodes `trusted_keys.json`; a missing file yields an empty
  /// store. A malformed file (not a JSON object, or entries that are
  /// not string→string pairs) throws [FormatException] rather than being
  /// silently re-armed — a silently reset store would re-trust an attacker's
  /// first observation.
  Future<Map<String, String>> _loadStore(String vaultRootPath) async {
    final path = _storePath(vaultRootPath);
    if (!await _fileSystem.fileExists(path)) return {};

    final decoded = jsonDecode(await _fileSystem.readFile(path));
    if (decoded is! Map) {
      throw FormatException('trusted_keys.json must contain a single JSON object, got ${decoded.runtimeType}');
    }
    final store = <String, String>{};
    decoded.forEach((key, value) {
      if (key is! String || value is! String) {
        throw FormatException('trusted_keys.json entries must be "identifier" -> "base64url key" string pairs; invalid entry: $key');
      }
      store[key] = value;
    });
    return store;
  }

  Future<void> _saveStore(String vaultRootPath, Map<String, String> store) async {
    final noetecDir = p.join(vaultRootPath, '.noetec');
    if (!await _fileSystem.directoryExists(noetecDir)) {
      await _fileSystem.createDirectory(noetecDir);
    }
    final path = _storePath(vaultRootPath);
    final tmp = '$path.tmp';
    await _fileSystem.writeFile(tmp, jsonEncode(store));
    try {
      await _fileSystem.renameFileOrDirectory(tmp, path);
    } on Object catch (error) {
      _logger.warning('Failed to publish trust store $path', error);
      try {
        if (await _fileSystem.fileExists(tmp)) {
          await _fileSystem.deleteFile(tmp);
        }
      } on Object catch (cleanupError) {
        _logger.warning('Failed to remove temporary trust store $tmp', cleanupError);
      }
      rethrow;
    }
  }
}
