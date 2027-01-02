// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Authorization for the sync pipeline (openspec/reference/sync-security.md
// §2, §5, §7, §9): the shared area is untrusted, so every sync round starts
// from the locally trusted owner key, verifies the owner-signed user registry
// and every user-signed device registry, and applies the strict allowlist: a
// stream's contributions are accepted only while its user and device are
// ACTIVE in the accepted verified registries.
//
// The registries themselves are the existing production registry_system
// (signed records + reconciliation live there); this module only loads and
// verifies them for the sync pipeline and answers authorization questions.
// Nothing here rewrites, repairs, or deletes registry files.
//
// Historical key verification (key rotation boundaries, §6) is deliberately
// narrow in the current contract: segment seals verify under the user's CURRENT
// registry key. The concrete historical-boundary encoding is an open part of
// the security contract, so closed-stream history under rotated keys is
// out of scope until that encoding is fixed.

import 'dart:io';

import 'package:logging/logging.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/service/canonical_json.dart' as cj;
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/registry_system/registry_signing.dart';
import 'package:path/path.dart' as p;

/// Why one registry file could not be accepted. Failures are reported with
/// the source; missing or invalid security data never weakens requirements
/// (§1) — it suspends new contributions while local data stays preserved.
final class RegistryLoadFailure {
  RegistryLoadFailure({required this.source, required this.reason});

  /// The file (canonical sync-relative path) that failed.
  final String source;
  final String reason;

  @override
  String toString() => 'registry rejected $source: $reason';
}

/// The accepted, verified registries of one sync round.
final class VerifiedRegistries {
  VerifiedRegistries({required this.ownerUserId, required this.trustedOwnerKey, required this.userRegistry, required Map<String, DeviceRegistry> deviceRegistries})
    : deviceRegistries = Map.unmodifiable(deviceRegistries);

  final String ownerUserId;

  /// The locally trusted, vault-scoped owner public key (base64url). Local
  /// trust state: shared contents never establish or replace it (§2).
  final String trustedOwnerKey;

  final UserRegistry userRegistry;
  final Map<String, DeviceRegistry> deviceRegistries;

  /// The current public key of [userId] when the user record is active
  /// (not a revocation tombstone) AND holds the `write` permission.
  /// Unknown or absent permissions grant nothing (§5); `null` otherwise.
  String? activeKeyFor(String userId) {
    final record = userRegistry.usersById[userId];
    if (record == null || record.isRemoved) return null;
    if (!record.permissions.contains('write')) return null;
    return record.publicKey;
  }

  /// Whether [deviceId] of [userId] is active in the verified device
  /// registry.
  bool isDeviceActive(String userId, String deviceId) {
    final registry = deviceRegistries[userId];
    if (registry == null) return false;
    final record = registry.devicesById[deviceId];
    return record != null && !record.isRemoved;
  }

  /// The verified key for [stream]'s user when BOTH the user and the
  /// device are active in the accepted registries AND the user holds the
  /// `write` permission; `null` otherwise (strict allowlist, §5, §7:
  /// missing, invalid, unknown, or revoked authorization — and unknown
  /// permissions — suspend new contributions).
  String? keyForActiveStream(StreamId stream) {
    final key = activeKeyFor(stream.userId);
    if (key == null) return null;
    return isDeviceActive(stream.userId, stream.deviceId) ? key : null;
  }
}

/// Loads and verifies the current registries from raw file bytes supplied by the
/// caller (the transport/file layer). Verification order follows
/// openspec/reference/sync-security.md §9 steps 1–2: the user registry under the trusted owner
/// key, then every device registry under its user's authorized current key.
class SyncRegistriesLoader {
  SyncRegistriesLoader({required this.crypto, RegistrySigning? signing}) : _signing = signing ?? RegistrySigning(crypto);

  final ICryptoService crypto;
  final RegistrySigning _signing;

  /// Verifies [usersJson] and every entry of [deviceJsons] (keyed by the
  /// user ID from the file name). Returns the verified registries plus one
  /// failure per file that could not be accepted. A missing users.json or
  /// an unverifiable one means NO registries are accepted (fail-closed):
  /// the returned result has [VerifiedRegistriesResult.accepted] == false.
  Future<VerifiedRegistriesResult> verify({
    required String ownerUserId,
    required String trustedOwnerKey,
    List<int>? usersJson,
    Map<String, List<int>> deviceJsons = const {},
  }) async {
    final failures = <RegistryLoadFailure>[];
    if (usersJson == null) {
      failures.add(RegistryLoadFailure(source: 'users.json', reason: 'missing: the user registry is required before any contribution can be authorized (§9)'));
      return VerifiedRegistriesResult(accepted: false, failures: failures);
    }

    final UserRegistry userRegistry;
    try {
      userRegistry = UserRegistry.fromWireMap(Map<String, dynamic>.from(cj.canonicalJson.decode(usersJson) as Map? ?? const {}));
      userRegistry.validate();
    } on Object catch (e) {
      failures.add(RegistryLoadFailure(source: 'users.json', reason: 'malformed: $e'));
      return VerifiedRegistriesResult(accepted: false, failures: failures);
    }

    final ownerKeyProvider = _StaticKeyProvider({ownerUserId: trustedOwnerKey});
    final userVerification = await _signing.verifyUserRegistry(userRegistry, ownerKeyProvider);
    if (!userVerification.valid) {
      failures.add(RegistryLoadFailure(source: 'users.json', reason: userVerification.issues.map((issue) => issue.toString()).join('; ')));
      return VerifiedRegistriesResult(accepted: false, failures: failures);
    }

    // The accepted user registry resolves every authorized user's current
    // key for device-registry verification (§9 step 2).
    final registryKeys = _RegistryKeys(ownerUserId: ownerUserId, trustedOwnerKey: trustedOwnerKey, users: userRegistry);
    final deviceRegistries = <String, DeviceRegistry>{};
    final sortedUserIds = deviceJsons.keys.toList()..sort();
    for (final userId in sortedUserIds) {
      final bytes = deviceJsons[userId]!;
      final DeviceRegistry registry;
      try {
        registry = DeviceRegistry.fromWireMap(Map<String, dynamic>.from(cj.canonicalJson.decode(bytes) as Map? ?? const {}));
        registry.validate();
      } on Object catch (e) {
        failures.add(RegistryLoadFailure(source: 'devices/$userId.json', reason: 'malformed: $e'));
        continue;
      }
      if (registry.userId != userId) {
        failures.add(RegistryLoadFailure(source: 'devices/$userId.json', reason: 'registry userId ${registry.userId} does not match the file name (§7)'));
        continue;
      }
      final verification = await _signing.verifyDeviceRegistry(registry, registryKeys);
      if (!verification.valid) {
        failures.add(RegistryLoadFailure(source: 'devices/$userId.json', reason: verification.issues.map((issue) => issue.toString()).join('; ')));
        continue;
      }
      deviceRegistries[userId] = registry;
    }

    final verified = VerifiedRegistries(ownerUserId: ownerUserId, trustedOwnerKey: trustedOwnerKey, userRegistry: userRegistry, deviceRegistries: deviceRegistries);
    return VerifiedRegistriesResult(accepted: true, registries: verified, failures: failures);
  }
}

/// The outcome of the registry verification pass.
final class VerifiedRegistriesResult {
  VerifiedRegistriesResult({required this.accepted, this.registries, required List<RegistryLoadFailure> failures}) : failures = List.unmodifiable(failures);

  /// `false` when the user registry could not be accepted: no new
  /// contributions may be applied this round (local data is untouched).
  final bool accepted;

  final VerifiedRegistries? registries;

  /// Per-file failures (rejected device registries do not reject the whole
  /// round — the affected user's contributions are simply unauthorized).
  final List<RegistryLoadFailure> failures;
}

final class _StaticKeyProvider implements IRegistryKeyProvider {
  _StaticKeyProvider(this._keys);

  final Map<String, String> _keys;

  @override
  Future<String?> identityKeyFor(String userId) async => _keys[userId];
}

/// Resolves device-registry signing keys from the ACCEPTED user registry:
/// the owner key is the locally trusted key; every other user resolves from
/// their verified record. A file never vouches for its own keys (§2).
final class _RegistryKeys implements IRegistryKeyProvider {
  _RegistryKeys({required this.ownerUserId, required this.trustedOwnerKey, required this.users});

  final String ownerUserId;
  final String trustedOwnerKey;
  final UserRegistry users;

  @override
  Future<String?> identityKeyFor(String userId) async {
    if (userId == ownerUserId) return trustedOwnerKey;
    final record = users.usersById[userId];
    if (record == null || record.isRemoved) return null;
    return record.publicKey;
  }
}

/// Supplies the verified registries for each sync round. Implementations
/// MUST refresh from durable local state on every call: authorization may
/// be revoked between rounds, and a pipeline must not keep applying on
/// stale authority (openspec/reference/sync-security.md §7, §9).
///
/// Returning `null` is fail-closed: the round applies no new contributions
/// while local data stays preserved. Implementations must never replace a
/// newer accepted revision with an older file (§7 "older state MUST NOT
/// silently replace accepted newer authorization") and must verify every
/// candidate under the locally trusted owner key before accepting it.
abstract interface class SyncRegistriesProvider {
  /// The registries to authorize THIS round, or null to fail closed.
  Future<VerifiedRegistries?> currentRegistries();
}

/// A [SyncRegistriesProvider] over the local vault's own `.sync` copies of
/// the registry files, for callers that keep a local copy of the shared
/// area (the common file-sync case). Every [currentRegistries] call
/// re-reads and re-verifies the files; the accepted result is cached and
/// only replaced by a verified file with a newer registry revision.
///
/// Update policy (reconciliation is preserved, not bypassed):
/// - candidate unverifiable or missing users.json → fail closed (null);
///   the previously accepted registries are NOT downgraded implicitly —
///   the caller decides when to drop them;
/// - candidate revision older than the accepted one → keep the accepted
///   registries (an older file never rolls authorization back or revives
///   a revoked identity, §7);
/// - candidate revision equal but bytes differ → a conflicting concurrent
///   update: the accepted registries win until a newer verified revision
///   arrives (a conflict never grants authority by itself);
/// - candidate newer and verified → becomes the accepted registries.
///
/// Per-record three-way reconciliation of same-revision edits remains the
/// registry_service's job on the writing side; this provider is the
/// read-side monotonic guard for sync rounds.
final class FileSyncRegistriesProvider implements SyncRegistriesProvider {
  FileSyncRegistriesProvider({required this.localSyncRoot, required this.ownerUserId, required this.trustedOwnerKey, required this.crypto});

  /// Native path of the local vault's `.sync` directory.
  final String localSyncRoot;
  final String ownerUserId;
  final String trustedOwnerKey;
  final ICryptoService crypto;

  VerifiedRegistries? _accepted;

  /// The last accepted registries (for inspection and tests).
  VerifiedRegistries? get accepted => _accepted;

  @override
  Future<VerifiedRegistries?> currentRegistries() async {
    final loader = SyncRegistriesLoader(crypto: crypto);
    final usersFile = File(p.join(localSyncRoot, 'users.json'));
    if (!usersFile.existsSync()) {
      return _failClosed('users.json is missing at $localSyncRoot');
    }
    final deviceJsons = <String, List<int>>{};
    final devicesDir = Directory(p.join(localSyncRoot, 'devices'));
    if (devicesDir.existsSync()) {
      for (final entity in devicesDir.listSync()) {
        if (entity is File && entity.path.endsWith('.json')) {
          final name = p.basename(entity.path);
          deviceJsons[name.substring(0, name.length - '.json'.length)] = await entity.readAsBytes();
        }
      }
    }
    final result = await loader.verify(ownerUserId: ownerUserId, trustedOwnerKey: trustedOwnerKey, usersJson: await usersFile.readAsBytes(), deviceJsons: deviceJsons);
    if (!result.accepted || result.registries == null) {
      return _failClosed('registry verification failed: ${result.failures.map((failure) => failure.toString()).join('; ')}');
    }
    final candidate = result.registries!;
    final accepted = _accepted;
    if (accepted != null) {
      final candidateRevision = candidate.userRegistry.revision;
      final acceptedRevision = accepted.userRegistry.revision;
      if (candidateRevision.compareTo(acceptedRevision) < 0) {
        // Older than accepted: never a silent rollback (§7).
        return accepted;
      }
      if (candidateRevision == acceptedRevision && !_sameBytes(accepted.userRegistry.toWireMap(), candidate.userRegistry.toWireMap())) {
        // Same revision, different content: a conflicting concurrent
        // update. The accepted registries hold until a newer verified
        // revision arrives.
        return accepted;
      }
    }
    _accepted = candidate;
    return candidate;
  }

  bool _sameBytes(Map<String, dynamic> a, Map<String, dynamic> b) => cj.canonicalJson.encode(a).toString() == cj.canonicalJson.encode(b).toString();

  VerifiedRegistries? _failClosed(String reason) {
    Logger('FileSyncRegistriesProvider').warning('registries unavailable, sync round fails closed: $reason');
    return null;
  }
}
