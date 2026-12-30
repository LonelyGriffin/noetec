// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'file_system_service.dart';
import 'per_vault_lock.dart';

/// Why an [InvitationStoreError] was raised.
enum InvitationStoreErrorReason {
  /// An invitation with the same id already exists.
  alreadyExists,

  /// No invitation with the requested id exists.
  unknown,

  /// The invitation exists but is not pending (used/cancelled) — or a
  /// resolution was attempted on a non-pending invitation.
  notPending,
}

/// A typed fail-closed failure of [InvitationStore].
///
/// Extends [StateError] (with the internal detail as the message) so existing
/// `on StateError` handling keeps working; the detail is for logs only and
/// must never be shown in the UI.
final class InvitationStoreError extends StateError {
  InvitationStoreError(this.reason, [String? detail]) : super(detail ?? reason.name);

  final InvitationStoreErrorReason reason;
}

/// The lifecycle state of a locally stored invitation.
///
/// Wire strings are the enum names (`'pending'`, `'used'`, `'cancelled'`).
enum InvitationStatus { pending, used, cancelled }

/// One owner-created invitation, persisted on the owner's device only.
///
/// The invitation record is vault-scoped **local** state: it lives under
/// `.noetec/` (outside the synced `.sync/` area) and never travels through
/// the shared folder — the out-of-band [secret] is the only part that leaves
/// the owner's device, embedded in the invitation payload
/// (openspec/reference/sync-security-v3.md §3.2: representation and transport are
/// implementation-defined).
final class StoredInvitation {
  const StoredInvitation({required this.id, required this.participantName, required this.secret, required this.status, required this.createdAtMs, this.resolvedAtMs});

  /// Unique invitation id (base64url, 16 random bytes at creation).
  final String id;

  /// The display name the owner assigned to the participant.
  final String participantName;

  /// The 256-bit invitation secret (base64url). Presented back by the
  /// participant's join request; a mismatch refuses confirmation.
  final String secret;

  final InvitationStatus status;

  /// Wall-clock creation time (ms since the Unix epoch).
  final int createdAtMs;

  /// Resolution time (used/cancelled), or `null` while pending.
  final int? resolvedAtMs;

  Map<String, dynamic> toJson() => {
    'id': id,
    'participantName': participantName,
    'secret': secret,
    'status': status.name,
    'createdAtMs': createdAtMs,
    if (resolvedAtMs != null) 'resolvedAtMs': resolvedAtMs,
  };

  factory StoredInvitation.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final participantName = json['participantName'];
    final secret = json['secret'];
    final statusName = json['status'];
    final createdAtMs = json['createdAtMs'];
    if (id is! String || id.isEmpty) {
      throw const FormatException('invitation entry has a missing or invalid "id"');
    }
    if (participantName is! String || participantName.isEmpty) {
      throw const FormatException('invitation entry has a missing or invalid "participantName"');
    }
    if (secret is! String || secret.isEmpty) {
      throw const FormatException('invitation entry has a missing or invalid "secret"');
    }
    final status = InvitationStatus.values.asNameMap()[statusName];
    if (status == null) {
      throw FormatException('invitation entry has an unknown "status": $statusName');
    }
    if (createdAtMs is! int) {
      throw const FormatException('invitation entry has a missing or invalid "createdAtMs" (expected an integer)');
    }
    final resolvedAtMs = json['resolvedAtMs'];
    if (resolvedAtMs != null && resolvedAtMs is! int) {
      throw const FormatException('invitation entry has an invalid "resolvedAtMs" (expected an integer or null)');
    }
    return StoredInvitation(id: id, participantName: participantName, secret: secret, status: status, createdAtMs: createdAtMs, resolvedAtMs: resolvedAtMs);
  }
}

/// Local persistence for the owner's invitations (`.noetec/invitations.json`).
///
/// Serves openspec/reference/sync-security-v3.md §3.2: "a used or cancelled invitation MUST NOT
/// authorize another enrollment". The canonical enforcement lives here, on
/// the owner's device: [requirePending] and [markResolved] re-check the
/// status under the per-vault lock, so a concurrent confirmation cannot
/// consume the same invitation twice.
///
/// Read-modify-write cycles are serialized per vault (the file store has no
/// atomicity) and committed through a `.tmp` + rename write, mirroring
/// [TrustStoreImpl]. A malformed store file throws [FormatException] rather
/// than being silently re-armed — silently dropping invitations could
/// re-authorize a consumed invitation.
class InvitationStore {
  InvitationStore(this._fileSystem);

  final IFileSystemService _fileSystem;
  final Logger _logger = Logger('invitation_store');
  final PerVaultLock _lock = PerVaultLock();

  /// `.noetec/invitations.json` — deliberately outside the syncable `.sync/`
  /// area (invitations are local, non-synced state, §2/§3.2).
  String storePath(String vaultRootPath) => p.join(vaultRootPath, '.noetec', 'invitations.json');

  /// All stored invitations (any status), newest first by creation time.
  Future<List<StoredInvitation>> list(String vaultRootPath) => _lock.run(vaultRootPath, () => _load(vaultRootPath));

  /// The invitation [id], or `null` when unknown.
  Future<StoredInvitation?> find(String vaultRootPath, String id) => _lock.run(vaultRootPath, () async => _byId(await _load(vaultRootPath), id));

  static StoredInvitation? _byId(List<StoredInvitation> invitations, String id) {
    for (final invitation in invitations) {
      if (invitation.id == id) return invitation;
    }
    return null;
  }

  /// Stores a new invitation in the [InvitationStatus.pending] state.
  ///
  /// Throws [InvitationStoreError] when an invitation with the same id already
  /// exists.
  Future<StoredInvitation> insertPending(String vaultRootPath, {required String id, required String participantName, required String secret, required int createdAtMs}) =>
      _lock.run(vaultRootPath, () async {
        final invitations = await _load(vaultRootPath);
        if (_byId(invitations, id) != null) {
          throw InvitationStoreError(InvitationStoreErrorReason.alreadyExists, 'invitation $id already exists');
        }
        final invitation = StoredInvitation(id: id, participantName: participantName, secret: secret, status: InvitationStatus.pending, createdAtMs: createdAtMs);
        await _saveLocked(vaultRootPath, [...invitations, invitation]);
        return invitation;
      });

  /// The invitation [id], refusing any state but [InvitationStatus.pending].
  ///
  /// A used or cancelled invitation never authorizes another enrollment
  /// (§3.2) — this is the canonical fail-closed check, re-evaluated under the
  /// per-vault lock on every call.
  Future<StoredInvitation> requirePending(String vaultRootPath, String id) => _lock.run(vaultRootPath, () async {
    final invitation = _byId(await _load(vaultRootPath), id);
    if (invitation == null) {
      throw InvitationStoreError(InvitationStoreErrorReason.unknown, 'unknown invitation $id');
    }
    if (invitation.status != InvitationStatus.pending) {
      throw InvitationStoreError(
        InvitationStoreErrorReason.notPending,
        'invitation $id is ${invitation.status.name}; a used or cancelled invitation MUST NOT authorize another enrollment (sync-security-v3 §3.2)',
      );
    }
    return invitation;
  });

  /// Moves the invitation [id] from [InvitationStatus.pending] to [status]
  /// (`used` after a confirmed enrollment, `cancelled` by the owner).
  ///
  /// The pending state is re-checked under the lock, so a concurrent
  /// resolution loses with [StateError] instead of double-consuming.
  Future<StoredInvitation> markResolved(String vaultRootPath, String id, InvitationStatus status, int resolvedAtMs) => _lock.run(vaultRootPath, () async {
    if (status == InvitationStatus.pending) {
      throw ArgumentError.value(status, 'status', 'markResolved only records used/cancelled transitions');
    }
    final invitations = await _load(vaultRootPath);
    final invitation = _byId(invitations, id);
    if (invitation == null) {
      throw InvitationStoreError(InvitationStoreErrorReason.unknown, 'unknown invitation $id');
    }
    if (invitation.status != InvitationStatus.pending) {
      throw InvitationStoreError(InvitationStoreErrorReason.notPending, 'invitation $id is already ${invitation.status.name}');
    }
    final resolved = StoredInvitation(
      id: invitation.id,
      participantName: invitation.participantName,
      secret: invitation.secret,
      status: status,
      createdAtMs: invitation.createdAtMs,
      resolvedAtMs: resolvedAtMs,
    );
    await _saveLocked(vaultRootPath, [
      for (final existing in invitations)
        if (existing.id == id) resolved else existing,
    ]);
    _logger.info('Invitation $id is now ${status.name}');
    return resolved;
  });

  /// Reads and decodes `invitations.json`; a missing file yields an empty
  /// list. A malformed file throws [FormatException] (fail closed).
  Future<List<StoredInvitation>> _load(String vaultRootPath) async {
    final path = storePath(vaultRootPath);
    if (!await _fileSystem.fileExists(path)) return const [];

    final decoded = jsonDecode(await _fileSystem.readFile(path));
    if (decoded is! Map) {
      throw FormatException('invitations.json must contain a single JSON object, got ${decoded.runtimeType}');
    }
    final entries = decoded['invitations'];
    if (entries is! List) {
      throw const FormatException('invitations.json must contain an "invitations" list');
    }
    final invitations = <StoredInvitation>[];
    for (final entry in entries) {
      if (entry is! Map || entry.keys.any((key) => key is! String)) {
        throw const FormatException('invitations.json entries must be JSON objects');
      }
      invitations.add(StoredInvitation.fromJson(entry.cast<String, dynamic>()));
    }
    return invitations;
  }

  Future<void> _saveLocked(String vaultRootPath, List<StoredInvitation> invitations) async {
    final noetecDir = p.join(vaultRootPath, '.noetec');
    if (!await _fileSystem.directoryExists(noetecDir)) {
      await _fileSystem.createDirectory(noetecDir);
    }
    final path = storePath(vaultRootPath);
    final tmp = '$path.tmp';
    await _fileSystem.writeFile(
      tmp,
      jsonEncode({
        'invitations': [for (final invitation in invitations) invitation.toJson()],
      }),
    );
    await _fileSystem.renameFileOrDirectory(tmp, path);
  }
}
