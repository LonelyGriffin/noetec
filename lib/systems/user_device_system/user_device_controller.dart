// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:bip39/bip39.dart' as bip39;
import 'package:command_it/command_it.dart';
import 'package:noetec/entity/device/device_identity.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/entity/vault.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/invitation_store.dart';
import 'package:noetec/service/onboarding_service.dart';
import 'package:noetec/service/secure_key_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/registry_system/registry_service.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

/// A user-facing error surfaced by a [UserDeviceController] command.
///
/// The original exception is wrapped into a short, non-sensitive message so
/// the UI can show it: internal state, paths, registry internals, and private
/// key material must never reach the screen or logs.
final class UserDeviceError implements Exception {
  UserDeviceError(this.message);

  /// The short, user-presentable message (e.g. "Invalid public key").
  final String message;

  @override
  String toString() => message;
}

/// A point-in-time, read-only view of the user & device state for the active
/// vault. It is the single source of truth the settings UI renders from; the
/// [UserDeviceController.refreshCommand] repopulates it.
///
/// Only **public** material is held here (names, ids, public keys, registry
/// records, invitation metadata). The identity seed and any private key are
/// never stored in this snapshot — they are read from secure storage on
/// demand and returned to the caller for one-time display (openspec/reference/sync-security-v3.md §3.3).
final class UserDeviceSnapshot {
  const UserDeviceSnapshot({
    required this.operator,
    required this.device,
    required this.users,
    required this.devices,
    required this.hasUsersRegistryFile,
    this.invitations = const [],
  });

  /// The local (operator) identity, or `null` when the vault has none.
  final UserIdentity? operator;

  /// The local device, or `null` when none could be resolved.
  final DeviceIdentity? device;

  /// The reconciled `users.json` registry, or `null` when absent **or not
  /// verifiable** (openspec/reference/sync-security-v3.md §9 step 1: the registry is verified under
  /// the locally trusted owner key — a device that has not recovered its
  /// identity yet cannot verify it even though the file is present).
  final UserRegistry? users;

  /// The reconciled `devices/<operatorId>.json` registry for the operator,
  /// or `null` when absent (or there is no operator identity).
  final DeviceRegistry? devices;

  /// Whether the vault has a `.sync/users.json` file at all (verified or
  /// not). Distinguishes "no registry yet" from "registry present but not
  /// verifiable on this device" — the latter is the restore-from-seed case.
  final bool hasUsersRegistryFile;

  /// The locally stored invitations of this device (openspec/reference/sync-security-v3.md §3.2;
  /// owner-side lifecycle state, `.noetec/`, outside `.sync`). Empty on
  /// devices that never created one. Public metadata only (ids, names,
  /// statuses) — never the invitation secret.
  final List<InvitationSummary> invitations;
}

/// Public metadata of one stored invitation (openspec/reference/sync-security-v3.md §3.2). The
/// invitation secret never reaches the snapshot.
final class InvitationSummary {
  const InvitationSummary({required this.id, required this.participantName, required this.status});

  final String id;
  final String participantName;

  /// `'pending'`, `'used'`, or `'cancelled'`.
  final String status;
}

/// Owns the reactive user & device state and exposes the user-facing
/// management operations as [Command]s (decisions-rationale.md §get_it DI ecosystem).
///
/// This is the application/system controller behind the settings user/device
/// panel: widgets call the commands and render the [state] notifier directly
/// — there is no ViewModel layer. It composes [IUserService] (identity and
/// seed), [IRegistryService] (registry files), [IDeviceService] (local
/// device), and [IOnboardingService] (signed user/device operations).
///
/// All flows operate on the currently open vault ([VaultSystem.currentVault])
/// and surface [UserDeviceError] when no vault is open.
final class UserDeviceController {
  UserDeviceController({
    required VaultSystem vaultSystem,
    required IUserService userService,
    required IDeviceService deviceService,
    required IRegistryService registry,
    required IOnboardingService onboarding,
    required ISecureKeyStore secureKeyStore,
    required IFileSystemService fileSystem,
  }) : _vaultSystem = vaultSystem,
       _userService = userService,
       _deviceService = deviceService,
       _registry = registry,
       _onboarding = onboarding,
       _secureKeyStore = secureKeyStore,
       _fileSystem = fileSystem {
    _vaultSystem.currentVault.addListener(_onVaultChanged);
  }

  final VaultSystem _vaultSystem;
  final IUserService _userService;
  final IDeviceService _deviceService;
  final IRegistryService _registry;
  final IOnboardingService _onboarding;
  final ISecureKeyStore _secureKeyStore;
  final IFileSystemService _fileSystem;

  /// The reactive user & device state. `null` until the first successful
  /// [refreshCommand] (or when no vault is open).
  final state = CustomValueNotifier<UserDeviceSnapshot?>(null);

  /// Reloads the operator identity, the local device, `users.json`, and the
  /// operator's device registry into [state].
  late final refreshCommand = Command.createAsyncNoParamNoResult(_refresh, debugName: 'userDeviceRefresh');

  /// Creates an individual invitation for one participant (owner only,
  /// openspec/reference/sync-security-v3.md §3.2 step 1) and returns it for out-of-band delivery
  /// to the participant. The invitation is persisted locally (`.noetec/`,
  /// outside `.sync`); its payload binds the vault id and the owner public
  /// key, signed by the owner key. The invitation alone does not authorize
  /// sync participation — the owner confirms the participant's
  /// key-possession proof via [confirmInvitationCommand] before any
  /// authorization is published (§3.2 steps 2–5).
  late final createInvitationCommand = Command.createAsync<({String participantName}), OwnerInvitation?>(
    _createInvitation,
    initialValue: null,
    debugName: 'userDeviceCreateInvitation',
  );

  /// Cancels a pending invitation (owner only). A cancelled invitation MUST
  /// NOT authorize another enrollment (§3.2).
  late final cancelInvitationCommand = Command.createAsyncNoResult<String>(_cancelInvitation, debugName: 'userDeviceCancelInvitation');

  /// Confirms a participant's join request (owner only, §3.2 step 4):
  /// verifies the pending invitation, the secret, and the key-possession
  /// proof, then publishes the signed `users.json` authorization and marks
  /// the invitation used.
  late final confirmInvitationCommand = Command.createAsyncNoResult<String>(_confirmInvitation, debugName: 'userDeviceConfirmInvitation');

  /// Joins the vault through a trusted invitation received out-of-band
  /// (participant side, §3.2 steps 2–3 and 5): establishes the trusted owner
  /// binding locally, creates the identity, registers the device, and
  /// returns the join request to deliver back to the owner.
  late final joinInvitationCommand = Command.createAsync<({String payload, String userName}), String?>(_joinInvitation, initialValue: null, debugName: 'userDeviceJoinInvitation');

  /// Tombstones a user in `users.json` (owner only, not the owner).
  late final revokeUserCommand = Command.createAsyncNoResult<String>(_revokeUser, debugName: 'userDeviceRevokeUser');

  /// Tombstones a device in the operator's `devices/<operatorId>.json`.
  late final revokeDeviceCommand = Command.createAsyncNoResult<String>(_revokeDevice, debugName: 'userDeviceRevokeDevice');

  /// Renames the local device (persisted to `.noetec/device.json`).
  late final renameDeviceCommand = Command.createAsyncNoResult<String>(_renameDevice, debugName: 'userDeviceRenameDevice');

  /// Restores the local identity from a 24-word BIP39 [mnemonic] and binds the
  /// local device. For vaults that already have an owner (`users.json`
  /// exists) but whose local device has no identity of its own.
  late final restoreIdentityCommand = Command.createAsyncNoResult<({String mnemonic, String? deviceName})>(_restoreIdentity, debugName: 'userDeviceRestoreIdentity');

  /// The currently open vault; user/device management requires one.
  VaultEntity get _activeVault {
    final vault = _vaultSystem.currentVault.value;
    if (vault == null) {
      throw UserDeviceError('No vault is open.');
    }
    return vault;
  }

  /// Whether the local operator is the owner of `users.json` (only the owner
  /// can add/revoke users).
  bool get isOperatorOwner {
    final snapshot = state.value;
    final operator = snapshot?.operator;
    final users = snapshot?.users;
    return operator != null && users != null && users.ownerUserId == operator.userId;
  }

  void _onVaultChanged() {
    // The state is tied to the open vault; a new (or no) vault invalidates it.
    state.value = null;
  }

  // --- Load ----------------------------------------------------------------

  Future<void> _refresh() async {
    final vault = _vaultSystem.currentVault.value;
    if (vault == null) {
      // No vault open: a legitimate empty state, not an error.
      state.value = null;
      return;
    }

    // The operator identity (from `.noetec/identity.json`).
    final operator = await _userService.loadIdentity(vault.rootPath);

    // The local device. `ensureDevice` is idempotent (vault open already
    // guarantees one); calling it keeps the in-memory device fresh.
    final device = await _deviceService.ensureDevice(vault.rootPath, vault.id);

    // The user registry (`users.json`), if present and valid.
    final users = await _safeLoad(() => _registry.loadUserRegistry());

    // Whether the file exists at all — distinct from "verifiable on this
    // device" (§9 step 1: without the locally trusted owner key the registry
    // cannot be verified, which is the restore-from-seed case).
    final hasUsersRegistryFile = await _fileSystem.fileExists(p.join(vault.rootPath, '.sync', 'users.json'));

    // The operator's device registry, if the operator exists.
    DeviceRegistry? devices;
    if (operator != null) {
      devices = await _safeLoad(() => _registry.loadDeviceRegistry(operator.userId));
    }

    // The locally stored invitations (owner-side lifecycle state, §3.2).
    // A malformed store must not take the panel down; the command surface
    // fails closed on it.
    List<InvitationSummary> invitations = const [];
    try {
      invitations = [
        for (final invitation in await _onboarding.listInvitations())
          InvitationSummary(id: invitation.id, participantName: invitation.participantName, status: invitation.status.name),
      ];
    } on Exception {
      invitations = const [];
    }

    state.value = UserDeviceSnapshot(operator: operator, device: device, users: users, devices: devices, hasUsersRegistryFile: hasUsersRegistryFile, invitations: invitations);
  }

  Future<T?> _safeLoad<T>(Future<T?> Function() loader) async {
    try {
      return await loader();
    } on Exception {
      // A corrupt/absent registry is a legitimate state (shown as "no
      // registry"); a load failure must not take the whole panel down.
      return null;
    }
  }

  // --- Seed (on demand, never stored in [state]) ---------------------------

  /// Reconstructs the 24-word BIP39 backup of the identity seed from secure
  /// storage and returns it for one-time display (openspec/reference/sync-security-v3.md §3.3).
  ///
  /// Returns `null` when the vault has no identity or the seed is not in
  /// secure storage. The mnemonic is not persisted anywhere and not held in
  /// reactive state — the caller shows it immediately and drops it.
  Future<String?> showSeed() async {
    final vault = _activeVault;
    final operator = await _userService.loadIdentity(vault.rootPath);
    if (operator == null) return null;

    final seedBase64Url = await _secureKeyStore.readIdentitySeed(vault.id);
    if (seedBase64Url == null) return null;

    final seed = base64UrlDecode(seedBase64Url);
    final hex = seed.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return bip39.entropyToMnemonic(hex);
  }

  // --- Operations ----------------------------------------------------------

  Future<OwnerInvitation> _createInvitation(({String participantName}) params) async {
    final name = params.participantName.trim();
    if (name.isEmpty) {
      throw UserDeviceError('Name must not be empty.');
    }
    try {
      final invitation = await _onboarding.createInvitation(participantName: name);
      await _refresh();
      return invitation;
    } catch (e) {
      throw _mapError(e);
    }
  }

  Future<void> _cancelInvitation(String invitationId) async {
    try {
      await _onboarding.cancelInvitation(invitationId);
      await _refresh();
    } catch (e) {
      throw _mapError(e, argumentMessage: 'Cannot cancel this invitation.');
    }
  }

  Future<void> _confirmInvitation(String requestPayload) async {
    final payload = requestPayload.trim();
    if (payload.isEmpty) {
      throw UserDeviceError('Paste the participant\'s join request first.');
    }
    try {
      await _onboarding.confirmInvitation(requestPayload: payload);
      await _refresh();
    } catch (e) {
      throw _mapError(e, argumentMessage: 'The join request is malformed.');
    }
  }

  Future<String> _joinInvitation(({String payload, String userName}) params) async {
    final payload = params.payload.trim();
    if (payload.isEmpty) {
      throw UserDeviceError('Paste the invitation first.');
    }
    final name = params.userName.trim();
    if (name.isEmpty) {
      throw UserDeviceError('Name must not be empty.');
    }
    try {
      final result = await _onboarding.joinFromInvitation(payload: payload, userName: name);
      await _refresh();
      return result.requestPayload;
    } catch (e) {
      throw _mapError(e);
    }
  }

  Future<void> _revokeUser(String userId) async {
    try {
      await _onboarding.revokeUserOnboarding(userId);
      await _refresh();
    } catch (e) {
      throw _mapError(e, argumentMessage: 'Cannot revoke this user.');
    }
  }

  Future<void> _revokeDevice(String deviceId) async {
    try {
      await _onboarding.revokeDeviceOnboarding(deviceId);
      await _refresh();
    } catch (e) {
      throw _mapError(e, argumentMessage: 'Cannot revoke this device.');
    }
  }

  Future<void> _renameDevice(String newName) async {
    final name = newName.trim();
    if (name.isEmpty) {
      throw UserDeviceError('Device name must not be empty.');
    }
    try {
      await _deviceService.renameDevice(_activeVault.rootPath, name);
      await _refresh();
    } catch (e) {
      throw _mapError(e);
    }
  }

  /// Restores the local identity from a 24-word BIP39 mnemonic and binds the
  /// local device. The derived identity key is deterministic; `restoreFromSeed`
  /// resolves the `userId` from the vault's `users.json` by public key.
  Future<void> _restoreIdentity(({String mnemonic, String? deviceName}) params) async {
    final trimmed = params.mnemonic.trim();
    if (trimmed.isEmpty) {
      throw UserDeviceError('Recovery seed must not be empty.');
    }
    final deviceName = _trimmedOr(params.deviceName);
    try {
      await _onboarding.restoreFromSeed(mnemonic: trimmed, deviceName: deviceName);
      await _refresh();
    } catch (e) {
      throw _mapError(e, argumentMessage: 'Invalid recovery seed or this seed does not belong to the vault.');
    }
  }

  String? _trimmedOr(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// True when the active vault has an established owner (`users.json`
  /// present) but the local device has no identity of its own — the case
  /// where the user restores their own identity from a 24-word seed (§3.3
  /// authorized recovery).
  ///
  /// The check is the registry **file's presence**, not its verified content:
  /// without the locally trusted owner key the registry cannot be verified on
  /// this device yet (§9 step 1) — that unverifiable-but-present state is
  /// exactly the restore case.
  bool get canRestoreIdentity {
    final snapshot = state.value;
    return snapshot != null && snapshot.operator == null && snapshot.hasUsersRegistryFile;
  }

  /// Translates a raw error from the services into a short, non-sensitive
  /// [UserDeviceError] for the UI. The domain layer throws typed
  /// errors with an enum reason ([OnboardingError], [RegistryError],
  /// [InvitationStoreError], [UserServiceError]) and [ArgumentError] for bad
  /// input; the reasons switch exhaustively below, so no raw message (which
  /// may embed ids/paths) ever reaches the screen. Anything unrecognized
  /// becomes the generic fallback.
  UserDeviceError _mapError(Object error, {String? argumentMessage}) {
    if (error is UserDeviceError) return error;
    if (error is ArgumentError) return UserDeviceError(argumentMessage ?? 'Invalid input.');
    if (error is OnboardingError) return UserDeviceError(_onboardingMessage(error.reason));
    if (error is InvitationStoreError) return UserDeviceError(_invitationStoreMessage(error.reason));
    if (error is RegistryError) return UserDeviceError(_registryMessage(error.reason));
    if (error is UserServiceError) return UserDeviceError(_userServiceMessage(error.reason));
    return UserDeviceError(_genericMessage);
  }

  static const String _genericMessage = 'Something went wrong. Please try again.';

  /// The user-facing copy for an [OnboardingErrorReason] (stable UI texts;
  /// never embeds ids/paths).
  String _onboardingMessage(OnboardingErrorReason reason) => switch (reason) {
    OnboardingErrorReason.noVaultOpen => 'No vault is open.',
    OnboardingErrorReason.vaultAlreadyHasOwner => 'This vault already has an owner.',
    OnboardingErrorReason.deviceAlreadyHasIdentity => 'This device already has an identity.',
    OnboardingErrorReason.usersRegistryMissing => 'This vault has no registered users.',
    OnboardingErrorReason.seedNotAuthorized => 'This seed does not belong to the vault.',
    OnboardingErrorReason.noLocalIdentity => 'No identity for this vault yet.',
    OnboardingErrorReason.notOwner => 'Only the owner can do that.',
    OnboardingErrorReason.ownerKeyConflict => 'A different owner key is already trusted on this device.',
    OnboardingErrorReason.noTrustStoreConfigured => _genericMessage,
    OnboardingErrorReason.invitationDifferentVault => 'This invitation belongs to a different vault.',
    OnboardingErrorReason.invitationVerificationFailed => 'This invitation is invalid or was tampered with.',
    OnboardingErrorReason.invitationSecretMismatch => 'The join request does not match the invitation.',
    OnboardingErrorReason.joinRequestDifferentVault => _genericMessage,
    OnboardingErrorReason.joinPossessionProofFailed => 'The join request failed the key check.',
  };

  /// The user-facing copy for an [InvitationStoreErrorReason].
  String _invitationStoreMessage(InvitationStoreErrorReason reason) => switch (reason) {
    InvitationStoreErrorReason.alreadyExists => 'Joining requires a trusted invitation from the owner.',
    InvitationStoreErrorReason.unknown => 'Unknown invitation.',
    InvitationStoreErrorReason.notPending => 'This invitation was already used or cancelled.',
  };

  /// The user-facing copy for a [RegistryErrorReason].
  String _registryMessage(RegistryErrorReason reason) => switch (reason) {
    RegistryErrorReason.notActive => 'No vault is open.',
    RegistryErrorReason.noLocalIdentity => 'No identity for this vault yet.',
    RegistryErrorReason.canonicalInvalid => _genericMessage,
    RegistryErrorReason.registryMissing => _genericMessage,
    RegistryErrorReason.notOwner => 'Only the owner can do that.',
    RegistryErrorReason.cannotRevokeOwner => 'The owner cannot be revoked.',
    RegistryErrorReason.cannotRotateOwner => _genericMessage,
    RegistryErrorReason.userRevoked => _genericMessage,
  };

  /// The user-facing copy for a [UserServiceErrorReason].
  String _userServiceMessage(UserServiceErrorReason reason) => switch (reason) {
    // A private key was requested for a user that is not the local identity —
    // historically surfaced as the authority message.
    UserServiceErrorReason.identityMismatch => 'Only the owner can do that.',
    UserServiceErrorReason.privateKeyMissing => _genericMessage,
  };

  /// Releases the listeners and notifiers.
  void dispose() {
    _vaultSystem.currentVault.removeListener(_onVaultChanged);
    refreshCommand.dispose();
    createInvitationCommand.dispose();
    cancelInvitationCommand.dispose();
    confirmInvitationCommand.dispose();
    joinInvitationCommand.dispose();
    revokeUserCommand.dispose();
    revokeDeviceCommand.dispose();
    renameDeviceCommand.dispose();
    restoreIdentityCommand.dispose();
    state.dispose();
  }
}
