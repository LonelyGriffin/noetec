// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/service/invitation_store.dart';
import 'package:noetec/service/secure_key_store.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/registry_system/registry_service.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

/// Why an [OnboardingError] was raised.
///
/// The enum is the stable contract between this service and
/// [UserDeviceController]: the controller switches exhaustively on the reason
/// and never inspects the (internal-only) detail message.
enum OnboardingErrorReason {
  /// No vault is open; every flow requires the active vault.
  noVaultOpen,

  /// The vault already has an identity/owner (vault creation is only for new
  /// vaults).
  vaultAlreadyHasOwner,

  /// This device already has an identity for the vault.
  deviceAlreadyHasIdentity,

  /// The vault has no (verifiable) `users.json` registry.
  usersRegistryMissing,

  /// The seed does not match any active record of the vault's `users.json`.
  seedNotAuthorized,

  /// The device has no local identity for the vault.
  noLocalIdentity,

  /// The operation is owner-only and the local user is not the owner.
  notOwner,

  /// A different owner key is already trusted for this vault (openspec/reference/sync-security.md §2).
  ownerKeyConflict,

  /// No trust store is configured on this device.
  noTrustStoreConfigured,

  /// The invitation belongs to a different vault.
  invitationDifferentVault,

  /// The invitation failed signature verification (tampered or corrupted).
  invitationVerificationFailed,

  /// The join request's secret does not match the invitation.
  invitationSecretMismatch,

  /// The join request belongs to a different vault.
  joinRequestDifferentVault,

  /// The join request failed the key-possession proof.
  joinPossessionProofFailed,
}

/// A typed, fail-closed failure of [IOnboardingService].
///
/// Extends [StateError] (with the internal detail as the message) so existing
/// `on StateError` handling keeps working; the detail may embed ids/paths and
/// is for logs only — the UI maps [reason] to a short, non-sensitive message.
final class OnboardingError extends StateError {
  OnboardingError(this.reason, [String? detail]) : super(detail ?? reason.name);

  final OnboardingErrorReason reason;
}

/// The outcome of [IOnboardingService.createVaultOnboarding]: the created
/// owner identity, the 24-word BIP39 backup of the identity seed (shown once,
/// decisions-rationale.md §Vault-scoped user keys and signed device registries), the local device, and the two registry files the flow wrote
/// (openspec/reference/sync-security.md §3.1: vault creation establishes the owner user, its
/// vault-specific key, and the owner's initial active device as signed
/// bootstrap state).
final class CreateVaultResult {
  const CreateVaultResult({required this.owner, required this.mnemonic, required this.userRegistry, required this.deviceRegistry, required this.device});

  /// The created owner identity.
  final UserIdentity owner;

  /// The 24-word BIP39 mnemonic backing up the 32-byte identity seed. It is
  /// the only copy that ever leaves secure storage: the UI shows it once for
  /// backup and never stores it again (decisions-rationale.md §Vault-scoped user keys and signed device registries).
  final String mnemonic;

  /// The `users.json` registry after the owner record was written
  /// (owner-signed: the owner signs the whole registry and every user
  /// record, §5).
  final UserRegistry userRegistry;

  /// The `devices/<ownerId>.json` registry after the first device record
  /// was written (§3.3).
  final DeviceRegistry deviceRegistry;

  /// The local (first) device bound to the owner.
  final DeviceIdentity device;
}

/// The outcome of [IOnboardingService.restoreFromSeed]: the restored identity
/// (deterministic in its public key) and the device registry after the local
/// device was bound.
final class RestoreResult {
  const RestoreResult({required this.identity, required this.deviceRegistry, required this.device});

  /// The restored identity. Its `userId` matches the existing `users.json`
  /// record when one was found by public key; otherwise it is a fresh UUID
  /// (the user is not yet registered and must be added by the owner).
  final UserIdentity identity;

  /// The `devices/<userId>.json` registry after the binding (the new device
  /// record is signed by the user's identity key, §3.3).
  final DeviceRegistry deviceRegistry;

  /// The local device that was bound.
  final DeviceIdentity device;
}

/// An individual invitation the owner created for one participant
/// (openspec/reference/sync-security.md §3.2 step 1).
final class OwnerInvitation {
  const OwnerInvitation({required this.id, required this.participantName, required this.payload});

  /// Unique invitation id (16 random bytes, base64url without padding).
  final String id;

  /// The display name the owner assigned to the participant.
  final String participantName;

  /// The implementation-defined invitation representation for out-of-band
  /// delivery to the participant (§3.2: QR encoding, invitation
  /// representation, and request transport are implementation-defined — no
  /// transport is imposed). Base64url (RFC 4648 §5) of a compact canonical
  /// JSON object (`v`, `vault`, `inv`, `sec`, `pn`, `ou`, `ok`, `sig`) that
  /// binds the vault id, the owner user id, and the **owner public key**,
  /// signed by the owner key. The embedded owner key is what makes the
  /// participant's trusted binding (§3.2 step 2) possible without reading
  /// anything from the shared folder.
  final String payload;
}

/// The outcome of [IOnboardingService.joinFromInvitation]: the participant's
/// freshly created identity, its bound device, and the join request to hand
/// back to the owner out-of-band (§3.2 step 3).
final class ParticipantJoinResult {
  const ParticipantJoinResult({required this.identity, required this.device, required this.requestPayload});

  /// The newly created vault-specific participant identity.
  final UserIdentity identity;

  /// The local device registered in the participant's signed device
  /// registry (§3.2 step 5).
  final DeviceIdentity device;

  /// The implementation-defined join request (base64url canonical JSON:
  /// `v`, `vault`, `inv`, `sec`, `uid`, `key`, `name`, `sig`) proving
  /// possession of the identity private key. Delivering it to the owner is
  /// out-of-band; QR is not required.
  final String requestPayload;
}

/// Orchestrates the user/device onboarding flows on top of the building
/// blocks: [IUserService] (identity + seed), [IRegistryService] (registry
/// files), [IDeviceService] (local device), and the key/secret stores they
/// use.
///
/// All flows are offline (no server) and operate on the currently open vault
/// ([VaultSystem.currentVault]); they throw [OnboardingError] (typed
/// [OnboardingErrorReason]) when no vault is open or a flow precondition
/// fails.
///
/// Flows (openspec/reference/sync-security.md §3, decisions-rationale.md §Vault-scoped user keys and signed device registries):
/// - [createVaultOnboarding] — vault creation: generate the owner identity +
///   the first device, write `users.json` (owner record, owner-signed) and
///   `devices/<ownerId>.json` (first device record, user-signed), and return
///   the 24-word seed for one-time backup (§3.1). Vault creation is the only
///   local owner bootstrap: the first opener of an identity-less vault MUST
///   NOT become the owner (§2/§3.2), so no first-opener bootstrap flow exists.
/// - [restoreFromSeed] — enter a 24-word seed, derive the identity key, and
///   bind the local device (§3.3: recovery of an additional device of an
///   already-authorized user). Requires the vault's `users.json` and an
///   authorized record for the derived key; the identity **key** is
///   deterministic, the `userId` is resolved from the user's record by public
///   key.
/// - [createInvitation] / [cancelInvitation] — the owner side of §3.2 step 1:
///   an individual invitation for one participant, persisted locally
///   (`.noetec/`, outside `.sync`); [listInvitations] exposes the local
///   lifecycle state (pending/used/cancelled).
/// - [joinFromInvitation] — the participant side (§3.2 steps 2, 3, 5):
///   validates the trusted payload, establishes the owner key as locally
///   trusted state (never from sync), creates the vault-specific identity,
///   registers the initial device, and returns the possession-proving join
///   request for the owner.
/// - [confirmInvitation] — §3.2 step 4: the owner verifies the pending
///   invitation, the secret, and the possession proof, then publishes the
///   signed `users.json` authorization with the participant's permissions
///   and marks the invitation used (a used/cancelled invitation never
///   authorizes again).
/// - [revokeDeviceOnboarding] — the owner of a device tombstones its record
///   in their own `devices/<userId>.json`.
/// - [revokeUserOnboarding] — the owner tombstones a user record in
///   `users.json`.
abstract interface class IOnboardingService {
  /// Creates the owner identity + first device and writes both registry files
  /// for a freshly created vault (§3.1). Throws [OnboardingError]
  /// ([OnboardingErrorReason.vaultAlreadyHasOwner]) when the vault already has
  /// an identity (an additional device of the owner recovers via
  /// [restoreFromSeed]).
  ///
  /// Failure semantics: when a step from identity creation on fails (e.g. a
  /// secure-storage or identity.json write, a registry write), the flow first
  /// rolls back what it created — the identity file and the services'
  /// in-memory reference to it, the identity seed/private key and the reverse
  /// seed→vault binding in secure storage, and the bootstrap `users.json` when
  /// the flow verified it created it (pre-existing state is never touched) —
  /// and then rethrows the ORIGINAL error. Cleanup failures are logged, not
  /// propagated. A retry afterwards sees the vault as identity-less and can
  /// run again.
  Future<CreateVaultResult> createVaultOnboarding({required String ownerName, String? deviceName});

  /// Restores the identity from a 24-word BIP39 [mnemonic] and binds the
  /// local device to it (regenerating the binding for an existing device is
  /// safe: `addDevice` keeps the original `addedAt`).
  ///
  /// Requires the vault's `users.json` and a record whose public key equals
  /// the derived key (§3.3: recovery binds a device of an **authorized**
  /// user); otherwise throws [OnboardingError] before any state is written.
  /// The identity **key** is deterministic; `restoreFromSeed` resolves the
  /// `userId` from the user's `users.json` record by public key. Refuses
  /// ([OnboardingErrorReason.deviceAlreadyHasIdentity]) when this device
  /// already holds a different identity.
  ///
  /// Failure semantics: when a step after [IUserService.restoreIdentity]
  /// fails (e.g. a secure-storage read, signing, or the device registry
  /// write), the flow restores the device registry file to its pre-restore
  /// bytes (or removes it when absent before) and — only when this device had
  /// no identity before the call — removes the restored identity and its
  /// secure-storage secrets including the reverse seed→vault binding. A
  /// pre-existing identity is never deleted by compensation. Cleanup failures
  /// are logged, not propagated, and the ORIGINAL error is rethrown.
  Future<RestoreResult> restoreFromSeed({required String mnemonic, String? deviceName});

  /// Creates an individual invitation for one participant (owner only,
  /// §3.2 step 1). Persists the invitation locally (`.noetec/`, outside the
  /// synced area) and returns [OwnerInvitation.payload] for out-of-band
  /// delivery to the participant.
  ///
  /// The payload carries the vault id and the owner public key, signed by
  /// the owner key — the participant establishes its trusted binding from
  /// the payload, never from sync contents (§2).
  Future<OwnerInvitation> createInvitation({required String participantName});

  /// Cancels a pending invitation (owner only). A cancelled invitation MUST
  /// NOT authorize another enrollment (§3.2).
  Future<void> cancelInvitation(String invitationId);

  /// The locally stored invitations of the active vault (any status; newest
  /// first). Empty on devices that never created one (non-owners).
  Future<List<StoredInvitation>> listInvitations();

  /// Joins the active vault through a trusted [payload] received
  /// out-of-band from the owner (§3.2 steps 2–3 and 5):
  ///
  /// 1. validates the payload (well-formed, for this vault, owner signature
  ///    intact) — malformed payloads are [ArgumentError], wrong-vault or
  ///    unverifiable payloads are [OnboardingError], and both leave no
  ///    trace;
  /// 2. establishes the owner public key as locally trusted state (§2) —
  ///    never from the shared folder;
  /// 3. creates the participant's vault-specific identity;
  /// 4. registers the initial device ID in the participant's signed device
  ///    registry;
  /// 5. returns the [ParticipantJoinResult.requestPayload] proving key
  ///    possession, to deliver back to the owner for confirmation.
  ///
  /// Failure semantics: when a step after the trust binding fails (e.g. a
  /// registry write or the possession-proof signing), the flow rolls back
  /// what it created — the participant identity (file + in-memory), its
  /// secure secrets including the reverse seed→vault binding, the device
  /// registry file it wrote (a pre-existing file is restored byte-identical),
  /// and the owner key it pinned (a binding that already existed before the
  /// join is never removed) — and then rethrows the ORIGINAL error. Cleanup
  /// failures are logged, not propagated, and a retry can establish the
  /// binding and create a fresh identity again.
  Future<ParticipantJoinResult> joinFromInvitation({required String payload, required String userName});

  /// Confirms a participant's join request (owner only, §3.2 step 4):
  /// verifies the invitation is still pending, the secret matches, and the
  /// request signature proves possession of the presented key; then
  /// publishes the signed `users.json` authorization with the write
  /// permission and marks the invitation used.
  ///
  /// A used or cancelled invitation MUST NOT authorize another enrollment
  /// (§3.2). The confirmation is **not** an atomic consume:
  /// [InvitationStore.requirePending] and [InvitationStore.markResolved] each
  /// re-check the pending state under the invitation store's per-vault lock,
  /// but the authorization is published in between. Publishing is idempotent
  /// (the same `userId`/`publicKey` record is simply re-issued), and the
  /// final `markResolved` decides the race: a concurrent confirmation loses
  /// with [InvitationStoreErrorReason.notPending] **after** the authorization
  /// was already published — the participant ends up authorized exactly
  /// once, and the losing caller surfaces an error.
  Future<UserRegistry> confirmInvitation({required String requestPayload});

  /// Revokes [deviceId] in the operator's own `devices/<operatorId>.json`
  /// (tombstone, §3.6). The registry enforces that the operator owns the
  /// device.
  Future<DeviceRegistry> revokeDeviceOnboarding(String deviceId);

  /// Revokes [userId] in `users.json` (tombstone, §3.6). The registry
  /// enforces that the operator is the owner and that the target is not the
  /// owner.
  Future<UserRegistry> revokeUserOnboarding(String userId);
}

class OnboardingServiceImpl implements IOnboardingService {
  OnboardingServiceImpl({
    required IFileSystemService fileSystem,
    required IDeviceService deviceService,
    required IUserService userService,
    required IRegistryService registry,
    required ICryptoService crypto,
    required IIdService idService,
    required VaultSystem vaultSystem,
    ISecureKeyStore? secureKeyStore,
    ITrustStore? trustStore,
  }) : _fileSystem = fileSystem,
       _deviceService = deviceService,
       _userService = userService,
       _registry = registry,
       _crypto = crypto,
       _vaultSystem = vaultSystem,
       _secureKeyStore = secureKeyStore,
       _trustStore = trustStore,
       _log = Logger('OnboardingService'),
       _invitations = InvitationStore(fileSystem);

  final IFileSystemService _fileSystem;
  final IDeviceService _deviceService;
  final IUserService _userService;
  final IRegistryService _registry;
  final ICryptoService _crypto;
  final VaultSystem _vaultSystem;
  final ISecureKeyStore? _secureKeyStore;
  final ITrustStore? _trustStore;
  final InvitationStore _invitations;
  final Logger _log;

  /// The currently open vault; onboarding operates only on the active vault.
  VaultEntity get _activeVault {
    final vault = _vaultSystem.currentVault.value;
    if (vault == null) {
      throw OnboardingError(OnboardingErrorReason.noVaultOpen, 'onboarding requires an open vault');
    }
    return vault;
  }

  // --- Flow 1: create vault / onboard the owner ----------------------------

  @override
  Future<CreateVaultResult> createVaultOnboarding({required String ownerName, String? deviceName}) async {
    final vault = _activeVault;
    final existing = await _userService.loadIdentity(vault.rootPath);
    if (existing != null) {
      throw OnboardingError(
        OnboardingErrorReason.vaultAlreadyHasOwner,
        'vault already has identity ${existing.userId}; createVaultOnboarding is only for new vaults (an additional device of the owner recovers via restoreFromSeed)',
      );
    }
    return _onboardOwner(vault: vault, ownerName: ownerName, deviceName: deviceName);
  }

  /// Creates the owner identity and first device and writes the two registry
  /// files (vault creation, §3.1).
  Future<CreateVaultResult> _onboardOwner({required VaultEntity vault, required String ownerName, String? deviceName}) async {
    final root = vault.rootPath;
    final trustStore = _trustStore;
    if (trustStore == null) {
      throw OnboardingError(OnboardingErrorReason.noTrustStoreConfigured, 'no trust store is configured on this device');
    }

    // The first device. `ensureDevice` is idempotent (vault creation/open
    // already guarantees one) — calling it here satisfies the "the owner's
    // initial active device" contract even for a caller that skips it. A
    // device has a deviceId and metadata only (§2): no device key pair is
    // generated or stored.
    final device = await _deviceService.ensureDevice(root, vault.id);

    // Compensation scope: everything from identity creation on runs inside
    // the rollback. `createIdentity` itself writes the three secure-storage
    // slots BEFORE identity.json, so a failure there (or in the users.json
    // existence check right after it) would orphan the seed, the private key,
    // and the reverse seed→vault binding. Whether users.json pre-existed is
    // resolved inside the scope; it stays null when the check itself fails,
    // and the rollback then conservatively keeps every registry file.
    final usersPath = p.join(root, '.sync', 'users.json');
    bool? usersExistedBefore;
    try {
      // The 24-word mnemonic is the one-time backup of the identity seed
      // (decisions-rationale.md §Vault-scoped user keys and signed device registries); it is returned for display, never persisted anywhere
      // but secure storage (and even there only the 32-byte seed, not the
      // mnemonic).
      final created = await _userService.createIdentity(root, vault.id, name: ownerName);

      usersExistedBefore = await _fileSystem.fileExists(usersPath);

      await _ensureSyncDirectories(root);

      // Owner record in users.json (owner-signed: the owner signs the whole
      // registry and every user record, §5).
      final userRegistry = await _registry.addUser(
        userId: created.identity.userId,
        name: created.identity.name,
        publicKey: created.identity.publicKey,
        permissions: const ['write'],
      );

      // First device record in devices/<ownerId>.json (§3.1, §7): a deviceId
      // and metadata only — devices carry no key material (§2).
      final deviceRegistry = await _registry.addDevice(deviceId: device.uuid, name: deviceName ?? device.name);

      // Local trust root (openspec/reference/sync-security.md §2, §5): the creator pins the
      // owner key it just derived. Sync rounds fail closed without it.
      await trustStore.establishKey(root, kVaultOwnerKeyId, created.identity.publicKey);

      _log.info('Onboarded owner ${created.identity.userId} with device ${device.uuid}');
      return CreateVaultResult(owner: created.identity, mnemonic: created.mnemonic, userRegistry: userRegistry, deviceRegistry: deviceRegistry, device: device);
    } catch (error, stackTrace) {
      // Roll back exactly what this flow created (never pre-existing state)
      // and rethrow the ORIGINAL error — cleanup failures are logged inside.
      await _rollbackOwnerBootstrap(root: root, vaultId: vault.id, usersPath: usersPath, usersExistedBefore: usersExistedBefore);
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Compensates a failed owner bootstrap: removes the created identity (file
  /// + in-memory) and its secure-storage secrets (seed, private key, and the
  /// reverse seed→vault binding). The `users.json` written by the failed flow
  /// is removed only when the flow verified it did not exist before — a null
  /// [usersExistedBefore] (the existence check itself failed) is conservative:
  /// `addUser` never ran, so whatever is on disk predates the flow and must be
  /// preserved.
  Future<void> _rollbackOwnerBootstrap({required String root, required String vaultId, required String usersPath, required bool? usersExistedBefore}) async {
    await _rollbackCreatedIdentity(root, vaultId);
    await _runCleanup('remove the owner key pinned by the failed bootstrap', () async {
      await _trustStore?.removeKey(root, kVaultOwnerKeyId);
    });
    if (usersExistedBefore == false) {
      await _runCleanup('remove the users.json written by the failed flow', () async {
        // The atomic write may also have left a sibling .tmp behind.
        for (final path in [usersPath, '$usersPath.tmp']) {
          if (await _fileSystem.fileExists(path)) {
            await _fileSystem.deleteFile(path);
          }
        }
      });
    }
  }

  /// Removes an identity created by a failed onboarding flow: the
  /// `.noetec/identity.json` file (and the services' in-memory reference to
  /// it) plus the secure-storage slots written for it — the seed under the
  /// vault id, the reverse seed→vault binding (the same slot family, keyed by
  /// the seed), and the identity private key. Every step is isolated: a
  /// cleanup failure is logged and never masks the original error.
  Future<void> _rollbackCreatedIdentity(String root, String vaultId) async {
    final keyStore = _secureKeyStore;
    final seed = keyStore == null ? null : await _runCleanup('read the identity seed', () => keyStore.readIdentitySeed(vaultId));
    await _runCleanup('delete the created identity', () => _userService.deleteIdentity(root));
    if (keyStore != null) {
      await _runCleanup('delete the identity seed', () => keyStore.deleteIdentitySeed(vaultId));
      if (seed != null) {
        await _runCleanup('delete the reverse seed binding', () => keyStore.deleteSeedVaultBinding(seed));
      }
      await _runCleanup('delete the identity private key', () => keyStore.deleteIdentityPrivateKey(vaultId));
    }
  }

  /// The content of [path], or null when the file does not exist.
  Future<String?> _readFileOrNull(String path) async {
    if (!await _fileSystem.fileExists(path)) return null;
    return _fileSystem.readFile(path);
  }

  /// Restores the device registry file around a failed join. A null [snapshot]
  /// means the file did not exist before the join: the file the join wrote is
  /// removed. A non-null snapshot is written back byte-identical, undoing an
  /// `addDevice` that modified a pre-existing file. The transient `.tmp`
  /// sibling of an interrupted atomic write is removed in both cases. No
  /// other registry file is ever touched, and cleanup failures are logged
  /// inside [_runCleanup], never thrown.
  Future<void> _rollbackDeviceRegistryFile(String path, String? snapshot) async {
    await _runCleanup('restore the device registry file', () async {
      if (snapshot != null) {
        await _fileSystem.writeFile(path, snapshot);
      } else if (await _fileSystem.fileExists(path)) {
        await _fileSystem.deleteFile(path);
      }
      final tmp = '$path.tmp';
      if (await _fileSystem.fileExists(tmp)) {
        await _fileSystem.deleteFile(tmp);
      }
    });
  }

  /// Runs one compensation step, logging — never throwing — on failure, so
  /// the original onboarding error is always the one the caller sees.
  Future<T?> _runCleanup<T>(String what, Future<T> Function() cleanup) async {
    try {
      return await cleanup();
    } catch (e) {
      _log.warning('onboarding compensation could not $what: $e');
      return null;
    }
  }

  // --- Flow 2: restore identity from seed ----------------------------------

  @override
  Future<RestoreResult> restoreFromSeed({required String mnemonic, String? deviceName}) async {
    final vault = _activeVault;
    final root = vault.rootPath;

    // Validate the mnemonic first, before touching any state.
    final entropy = entropyFromMnemonic(mnemonic);

    // The users.json registry is the authoritative source of the restored
    // user's id (IUserService.restoreIdentity): a record whose public key
    // matches the derived key keeps its userId, so the restored identity
    // lines up with the registry record that the owner signed. Recovery binds
    // an additional device of an already-authorized user (§3.3), so the
    // registry MUST exist and MUST authorize the derived key — otherwise the
    // flow refuses before writing anything (no identity, no device record).
    //
    // Fail-closed on revocation (§5): a tombstoned record (non-null removedAt)
    // is not an authorization — a revoked user MUST NOT restore an identity
    // or register a device, even though their public key still matches.
    //
    // The lookup reads the raw file: a recovering device has no trusted owner
    // key yet, so the registry service cannot verify users.json (§9 step 1
    // requires the trusted owner key) and would return null. That is fine for
    // the pubkey→userId resolution — the file's signatures are enforced
    // wherever the registry is consumed, and a forged binding cannot produce
    // a valid device-registry signature without the restored private key.
    final derived = await _crypto.deriveIdentityKeyPair(entropy);
    final existingUsers = await _readUsersRegistry(root);
    if (existingUsers == null) {
      throw OnboardingError(
        OnboardingErrorReason.usersRegistryMissing,
        'this vault has no users.json; a recovery seed only restores a device of an authorized user (sync-security §3.3)',
      );
    }
    String? resolvedUserId;
    for (final record in existingUsers.users) {
      if (record.isRemoved) continue; // a revocation tombstone authorizes nothing (§5)
      if (record.publicKey == derived.publicKeyBase64Url) {
        resolvedUserId = record.userId;
        break;
      }
    }
    if (resolvedUserId == null) {
      throw OnboardingError(
        OnboardingErrorReason.seedNotAuthorized,
        'this seed does not belong to the vault: no active users.json record has the derived public key — the vault is owned by ${existingUsers.ownerUserId}',
      );
    }

    final existing = await _userService.loadIdentity(root);
    if (existing != null && existing.publicKey != derived.publicKeyBase64Url) {
      throw OnboardingError(OnboardingErrorReason.deviceAlreadyHasIdentity, 'this device already has identity ${existing.userId}; refusing to overwrite it with $resolvedUserId');
    }

    final device = await _deviceService.ensureDevice(root, vault.id);
    final deviceRegistryPath = p.join(root, '.sync', 'devices', '$resolvedUserId.json');
    final deviceRegistrySnapshot = await _readFileOrNull(deviceRegistryPath);

    try {
      final identity = await _userService.restoreIdentity(root, vault.id, mnemonic, userId: resolvedUserId);

      await _ensureSyncDirectories(root);
      final deviceRegistry = await _registry.addDevice(deviceId: device.uuid, name: deviceName ?? device.name);

      _log.info('Restored identity ${identity.userId} and bound device ${device.uuid}');
      return RestoreResult(identity: identity, deviceRegistry: deviceRegistry, device: device);
    } catch (error, stackTrace) {
      if (existing == null) {
        await _rollbackCreatedIdentity(root, vault.id);
      }
      await _rollbackDeviceRegistryFile(deviceRegistryPath, deviceRegistrySnapshot);
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  // --- Flow 3b: trusted invitation lifecycle (§3.2) ---------------------------

  @override
  Future<OwnerInvitation> createInvitation({required String participantName}) async {
    final vault = _activeVault;
    final root = vault.rootPath;
    final owner = await _requireOwner();

    final name = participantName.trim();
    if (name.isEmpty) {
      throw ArgumentError.value(participantName, 'participantName', 'must not be empty');
    }

    final id = base64UrlEncodeNoPad(_randomBytes(16));
    final secret = base64UrlEncodeNoPad(_randomBytes(32));
    // The identity is already in memory (`_requireOwner` loaded it), so the
    // key resolves without a second identity.json read.
    final ownerKey = await _userService.identityPrivateKeyFor(vault.id, owner.userId);
    final unsigned = _invitationWire(vaultId: vault.id, invitationId: id, secret: secret, participantName: name, ownerUserId: owner.userId, ownerKey: owner.publicKey);
    final signed = await _crypto.sign(ownerKey, canonicalJson.encode(unsigned));
    await _invitations.insertPending(root, id: id, participantName: name, secret: secret, createdAtMs: DateTime.now().millisecondsSinceEpoch);

    _log.info('Created invitation $id for $name');
    return OwnerInvitation(id: id, participantName: name, payload: base64UrlEncodeNoPad(canonicalJson.encode({...unsigned, 'sig': signed})));
  }

  @override
  Future<void> cancelInvitation(String invitationId) async {
    final vault = _activeVault;
    await _requireOwner();
    await _invitations.markResolved(vault.rootPath, invitationId, InvitationStatus.cancelled, DateTime.now().millisecondsSinceEpoch);
    _log.info('Cancelled invitation $invitationId');
  }

  @override
  Future<List<StoredInvitation>> listInvitations() async {
    final vault = _activeVault;
    return _invitations.list(vault.rootPath);
  }

  @override
  Future<ParticipantJoinResult> joinFromInvitation({required String payload, required String userName}) async {
    final vault = _activeVault;
    final root = vault.rootPath;

    // Steps 1–2 of §3.2: validate the invitation and establish the trusted
    // owner binding. Everything here is read-only: failures refuse before
    // any state is written (fail closed, non-destructive).
    final wire = _decodeInvitation(payload);
    if (wire.vaultId != vault.id) {
      throw OnboardingError(OnboardingErrorReason.invitationDifferentVault, 'this invitation is for a different vault');
    }
    if (!await _crypto.verify(wire.ownerKey, canonicalJson.encode(wire.unsigned), wire.signature)) {
      throw OnboardingError(OnboardingErrorReason.invitationVerificationFailed, 'the invitation failed verification (it was tampered with or is corrupted)');
    }
    final existing = await _userService.loadIdentity(root);
    if (existing != null) {
      throw OnboardingError(OnboardingErrorReason.deviceAlreadyHasIdentity, 'this device already has an identity for the vault');
    }
    final trustStore = _trustStore;
    if (trustStore == null) {
      throw OnboardingError(OnboardingErrorReason.noTrustStoreConfigured, 'no trust store is configured on this device');
    }
    final pinned = (await trustStore.pinnedKeys(root))[kVaultOwnerKeyId];
    if (pinned != null && pinned != wire.ownerKey) {
      // openspec/reference/sync-security.md §2: the stored key stays authoritative; a conflicting
      // invitation is a substitution attempt, not a silent re-bind.
      throw OnboardingError(OnboardingErrorReason.ownerKeyConflict, 'a different owner key is already trusted for this vault');
    }
    final name = userName.trim();
    if (name.isEmpty) {
      throw ArgumentError.value(userName, 'userName', 'must not be empty');
    }

    // Step 2 (write): pin the owner key delivered through the trusted
    // invitation — the vault/owner binding is established locally, never
    // from shared-folder contents (§2).
    //
    // Whether this flow pins the binding: a key can already be pinned here
    // only when it equals wire.ownerKey (a different pinned key threw above),
    // in which case the binding predates the flow and a rollback MUST NOT
    // remove it.
    final bindingEstablishedHere = pinned == null;
    await trustStore.establishKey(root, kVaultOwnerKeyId, wire.ownerKey);

    // Device-registry snapshot for the rollback: `addDevice` writes
    // .sync/devices/<userId>.json, and a failure after that write must not
    // leave the file behind — the join's identity is rolled back, so its
    // device registry would be an unowned orphan that a retry (fresh userId)
    // could never reach. Null snapshot = the file did not exist before this
    // join; non-null = its exact bytes, restored on rollback.
    String? deviceRegistryPath;
    String? deviceRegistrySnapshot;
    try {
      // Step 3: create the vault-specific participant identity.
      final created = await _userService.createIdentity(root, vault.id, name: name);

      // Step 5: register the initial device ID in the participant's signed
      // device registry before contributing entries (§3.1/§3.2).
      final device = await _deviceService.ensureDevice(root, vault.id);
      await _ensureSyncDirectories(root);
      deviceRegistryPath = p.join(root, '.sync', 'devices', '${created.identity.userId}.json');
      deviceRegistrySnapshot = await _readFileOrNull(deviceRegistryPath);
      await _registry.addDevice(deviceId: device.uuid, name: device.name);

      // The possession proof for the owner: a signature over the join-request
      // fields with the freshly created identity private key (already in
      // memory via `createIdentity` above).
      final privateKey = await _userService.identityPrivateKeyFor(vault.id, created.identity.userId);
      final requestUnsigned = <String, dynamic>{
        'v': 'dev',
        'vault': vault.id,
        'inv': wire.invitationId,
        'sec': wire.secret,
        'uid': created.identity.userId,
        'key': created.identity.publicKey,
        'name': name,
      };
      final requestSignature = await _crypto.sign(privateKey, canonicalJson.encode(requestUnsigned));

      _log.info('Joined vault ${vault.id} via invitation ${wire.invitationId} as ${created.identity.userId}');
      return ParticipantJoinResult(
        identity: created.identity,
        device: device,
        requestPayload: base64UrlEncodeNoPad(canonicalJson.encode({...requestUnsigned, 'sig': requestSignature})),
      );
    } catch (error, stackTrace) {
      // Roll back exactly what this join created: the participant identity +
      // its secrets, the device registry file it wrote (restoring a
      // pre-existing file byte-identical), and the owner binding pinned above
      // only when this flow pinned it. The original error is rethrown;
      // cleanup failures are logged inside, so a retry starts from a clean,
      // identity-less device.
      await _rollbackCreatedIdentity(root, vault.id);
      if (deviceRegistryPath != null) {
        await _rollbackDeviceRegistryFile(deviceRegistryPath, deviceRegistrySnapshot);
      }
      if (bindingEstablishedHere) {
        await _runCleanup('remove the owner key pinned by the failed join', () => trustStore.removeKey(root, kVaultOwnerKeyId));
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  Future<UserRegistry> confirmInvitation({required String requestPayload}) async {
    final vault = _activeVault;
    final root = vault.rootPath;
    await _requireOwner();

    final request = _decodeJoinRequest(requestPayload);
    if (request.vaultId != vault.id) {
      throw OnboardingError(OnboardingErrorReason.joinRequestDifferentVault, 'this join request is for a different vault');
    }
    // The invitation must be pending, and the presented secret must match —
    // holding the secret proves the requester received the invitation. The
    // pending state is read under the store lock here, but this is not the
    // race decider: the final markResolved below re-checks it and the loser
    // of a concurrent confirmation fails there (after publication).
    final invitation = await _invitations.requirePending(root, request.invitationId);
    if (invitation.secret != request.secret) {
      throw OnboardingError(OnboardingErrorReason.invitationSecretMismatch, 'the join request does not match the invitation (wrong secret)');
    }
    // §3.2 step 3: the signature must verify under the presented public key —
    // proof of possession of the vault-specific identity private key.
    if (!await _crypto.verify(request.publicKey, canonicalJson.encode(request.unsigned), request.signature)) {
      throw OnboardingError(OnboardingErrorReason.joinPossessionProofFailed, 'the join request failed the key-possession proof');
    }

    // §3.2 step 4: the owner confirms and publishes signed authorization
    // with the participant's permissions (§5: the application vocabulary;
    // unknown permissions grant nothing).
    final registry = await _registry.addUser(userId: request.userId, name: request.userName, publicKey: request.publicKey, permissions: const ['write']);

    // Only after the authorization is published does the invitation become
    // used — a failure above leaves it pending, never half-consumed.
    // markResolved re-checks the pending state under the store lock and is
    // the race decider: a concurrent confirmation that also passed
    // requirePending and published the (idempotent) authorization loses here
    // with notPending, after the publication.
    await _invitations.markResolved(root, request.invitationId, InvitationStatus.used, DateTime.now().millisecondsSinceEpoch);
    _log.info('Confirmed invitation ${request.invitationId}: ${request.userId} is now authorized');
    return registry;
  }

  /// The local identity, refusing every caller that is not the vault owner
  /// (the owner administers invitations and confirmations, §3.2 steps 1/4).
  Future<UserIdentity> _requireOwner() async {
    final vault = _activeVault;
    final identity = await _userService.loadIdentity(vault.rootPath);
    if (identity == null) {
      throw OnboardingError(OnboardingErrorReason.noLocalIdentity, 'no local identity for this vault');
    }
    final users = await _registry.loadUserRegistry();
    if (users == null) {
      throw OnboardingError(OnboardingErrorReason.usersRegistryMissing, 'this vault has no verifiable users.json; refusing to act without the vault registry');
    }
    if (users.ownerUserId != identity.userId) {
      throw OnboardingError(OnboardingErrorReason.notOwner, 'only the owner (${users.ownerUserId}) can administer invitations; local user is ${identity.userId}');
    }
    return identity;
  }

  // --- Flows 4 & 5: revocation ---------------------------------------------

  @override
  Future<DeviceRegistry> revokeDeviceOnboarding(String deviceId) async {
    // The operator must own the device (devices/<operatorId>.json); the
    // registry enforces it and throws otherwise.
    final registry = await _registry.revokeDevice(deviceId);
    _log.info('Revoked device $deviceId from ${registry.userId}');
    return registry;
  }

  @override
  Future<UserRegistry> revokeUserOnboarding(String userId) async {
    // The operator must be the owner, and the owner cannot revoke themself;
    // the registry enforces both.
    final registry = await _registry.revokeUser(userId);
    _log.info('Revoked user $userId from users.json');
    return registry;
  }

  // --- Helpers --------------------------------------------------------------

  // --- Invitation wire helpers (implementation-defined representation, §3.2) --

  /// The unsigned wire fields of an invitation payload.
  Map<String, dynamic> _invitationWire({
    required String vaultId,
    required String invitationId,
    required String secret,
    required String participantName,
    required String ownerUserId,
    required String ownerKey,
  }) => {'v': 'dev', 'vault': vaultId, 'inv': invitationId, 'sec': secret, 'pn': participantName, 'ou': ownerUserId, 'ok': ownerKey};

  Map<String, dynamic> _decodeWireMap(String payload, String what) {
    final Map<String, dynamic> map;
    try {
      final decoded = canonicalJson.decode(base64UrlDecode(payload));
      if (decoded is! Map || decoded.keys.any((key) => key is! String)) {
        throw const FormatException('payload is not a JSON object');
      }
      map = decoded.cast<String, dynamic>();
      if (base64UrlEncodeNoPad(canonicalJson.encode(map)) != payload) {
        throw const FormatException('payload is not byte-canonical base64url JSON');
      }
    } on FormatException catch (e) {
      throw ArgumentError.value(what, what, 'malformed $what (expected base64url canonical JSON): $e');
    }
    return map;
  }

  String _wireString(Map<String, dynamic> map, String key, String what) {
    final value = map[key];
    if (value is! String || value.isEmpty) {
      throw ArgumentError.value(key, key, 'missing or invalid in the $what');
    }
    return value;
  }

  /// A required 32-byte base64url Ed25519 public key field (§2).
  String _wirePublicKey(Map<String, dynamic> map, String key, String what) => _validateIdentityKey(_wireString(map, key, what));

  /// A required 64-byte base64url Ed25519 signature field (§2).
  String _wireSignature(Map<String, dynamic> map, String what) {
    final value = _wireString(map, 'sig', what);
    final List<int> bytes;
    try {
      bytes = base64UrlDecode(value);
    } on FormatException {
      throw ArgumentError.value('sig', 'sig', 'not valid base64url in the $what');
    }
    if (bytes.length != 64) {
      throw ArgumentError.value('sig', 'sig', 'an Ed25519 signature must be 64 bytes in the $what');
    }
    return value;
  }

  /// Parses and field-validates an invitation [payload]; [ArgumentError] on
  /// a malformed payload (fail closed, before any state is touched).
  ({String vaultId, String invitationId, String secret, String ownerKey, String signature, Map<String, dynamic> unsigned}) _decodeInvitation(String payload) {
    final map = _decodeWireMap(payload, 'invitation');
    if (map['v'] != 'dev') {
      throw ArgumentError.value(map['v'], 'v', 'unsupported invitation marker (expected "dev")');
    }
    final vaultId = _wireString(map, 'vault', 'invitation');
    final invitationId = _wireString(map, 'inv', 'invitation');
    final secret = _wireString(map, 'sec', 'invitation');
    final participantName = _wireString(map, 'pn', 'invitation');
    final ownerUserId = _wireString(map, 'ou', 'invitation');
    final ownerKey = _wirePublicKey(map, 'ok', 'invitation');
    final signature = _wireSignature(map, 'invitation');
    final unsigned = <String, dynamic>{'v': 'dev', 'vault': vaultId, 'inv': invitationId, 'sec': secret, 'pn': participantName, 'ou': ownerUserId, 'ok': ownerKey};
    return (vaultId: vaultId, invitationId: invitationId, secret: secret, ownerKey: ownerKey, signature: signature, unsigned: unsigned);
  }

  /// Parses and field-validates a join [requestPayload]; [ArgumentError] on
  /// a malformed request.
  ({String vaultId, String invitationId, String secret, String userId, String publicKey, String userName, String signature, Map<String, dynamic> unsigned}) _decodeJoinRequest(
    String requestPayload,
  ) {
    final map = _decodeWireMap(requestPayload, 'join request');
    if (map['v'] != 'dev') {
      throw ArgumentError.value(map['v'], 'v', 'unsupported join-request marker (expected "dev")');
    }
    final vaultId = _wireString(map, 'vault', 'join request');
    final invitationId = _wireString(map, 'inv', 'join request');
    final secret = _wireString(map, 'sec', 'join request');
    final userId = _wireString(map, 'uid', 'join request');
    final publicKey = _wirePublicKey(map, 'key', 'join request');
    final userName = _wireString(map, 'name', 'join request');
    final signature = _wireSignature(map, 'join request');
    final unsigned = <String, dynamic>{'v': 'dev', 'vault': vaultId, 'inv': invitationId, 'sec': secret, 'uid': userId, 'key': publicKey, 'name': userName};
    return (vaultId: vaultId, invitationId: invitationId, secret: secret, userId: userId, publicKey: publicKey, userName: userName, signature: signature, unsigned: unsigned);
  }

  List<int> _randomBytes(int length) {
    final random = Random.secure();
    return List<int>.generate(length, (_) => random.nextInt(256));
  }

  /// Ensures `.sync/` and `.sync/devices/` exist. Vault creation only creates
  /// `.sync/pages/`, and the registry's atomic writes do not create parent
  /// directories — so the onboarding flows create them explicitly.
  Future<void> _ensureSyncDirectories(String root) async {
    final sync = p.join(root, '.sync');
    if (!await _fileSystem.directoryExists(sync)) {
      await _fileSystem.createDirectory(sync);
    }
    final devices = p.join(sync, 'devices');
    if (!await _fileSystem.directoryExists(devices)) {
      await _fileSystem.createDirectory(devices);
    }
  }

  /// Validates an exact, unpadded base64url Ed25519 identity key (§2).
  /// Throws [ArgumentError] when the input is not a canonical 32-byte key.
  String _validateIdentityKey(String publicKeyBase64Url) {
    final List<int> bytes;
    try {
      bytes = base64UrlDecode(publicKeyBase64Url);
    } on FormatException {
      throw ArgumentError.value(publicKeyBase64Url, 'publicKeyBase64Url', 'not a valid base64url key');
    }
    if (bytes.length != 32) {
      throw ArgumentError.value(bytes.length, 'publicKeyBase64Url', 'an Ed25519 public key must be 32 bytes');
    }
    return publicKeyBase64Url;
  }

  /// Reads `.sync/users.json` structurally (current development wire, no signature
  /// verification): null when absent or malformed.
  ///
  /// Used by [restoreFromSeed] to resolve the restored user's id by public
  /// key — a recovering device has no trusted owner key yet, so verified
  /// loading through the registry service is impossible by design (§9 step 1).
  Future<UserRegistry?> _readUsersRegistry(String root) async {
    final path = p.join(root, '.sync', 'users.json');
    if (!await _fileSystem.fileExists(path)) return null;
    try {
      final map = (jsonDecode(await _fileSystem.readFile(path)) as Map).cast<String, dynamic>();
      final registry = UserRegistry.fromWireMap(map);
      registry.validate();
      return registry;
    } on FormatException {
      return null;
    }
  }
}
